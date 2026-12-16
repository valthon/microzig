//! Formatting for firmware with many log call sites, with less code per call
//! site than `std.Io.Writer.print`.
//!
//! With `print`, each call site carries the code that loads every argument
//! and passes it to its formatter. Here each argument is passed by address to
//! a function generated per (type, placeholder) pair, shared by every call
//! site that prints that type the same way. A comptime argument whose value
//! alone decides its output (an integer, an enum without a `format` method or
//! the like) is formatted into
//! the literals; a comptime pointer is printed at run time from a constant
//! copy, since the memory it points to may be run-time memory. The output is
//! the bytes `print` writes: the format is split the way `print` parses it,
//! and each argument goes through `print` with its own placeholder.
const std = @import("std");
const Writer = std.Io.Writer;

const PrintFn = fn (value: *const anyopaque, output: *Writer) Writer.Error!void;

/// A literal and the argument printed after it.
const Piece = struct {
    literal: []const u8,
    /// Byte offset of the argument in the argument tuple.
    offset: usize,
    /// The address of a comptime argument's value, used instead of `offset`.
    constant: ?*const anyopaque = null,
    /// Null for the literal after the last argument.
    print: ?*const PrintFn,
};

/// A format and the address of its arguments, printed with `{f}`. The
/// arguments must outlive every `format` call.
pub const Message = struct {
    context: *const anyopaque,
    render: *const PrintFn,

    pub fn format(self: Message, output: *Writer) Writer.Error!void {
        try self.render(self.context, output);
    }
};

pub fn message(comptime format: []const u8, args: anytype) Message {
    return .{ .context = args, .render = render(format, @TypeOf(args.*)) };
}

fn render(comptime format: []const u8, comptime Args: type) *const PrintFn {
    return &struct {
        fn print(context: *const anyopaque, output: *Writer) Writer.Error!void {
            if (comptime split(format, Args)) |pieces| {
                const base: [*]const u8 = @ptrCast(context);
                inline for (pieces) |piece| {
                    if (piece.literal.len != 0) try output.writeAll(piece.literal);
                    if (piece.print) |print_argument| {
                        const address: *const anyopaque = piece.constant orelse base + piece.offset;
                        try print_argument(address, output);
                    }
                }
            } else {
                const args: *const Args = @ptrCast(@alignCast(context));
                try output.print(format, args.*);
            }
        }
    }.print;
}

fn print_value(comptime T: type, comptime placeholder: []const u8) *const PrintFn {
    return &struct {
        noinline fn print(value: *const anyopaque, output: *Writer) Writer.Error!void {
            const typed: *const T = @ptrCast(@alignCast(value));
            try output.print("{" ++ placeholder ++ "}", .{typed.*});
        }
    }.print;
}

/// Whether `print` would read an argument other than the next one: an
/// explicit position or name, or a width or precision taken from an argument.
fn reorders(comptime placeholder: []const u8) bool {
    const parsed = std.fmt.Placeholder.parse(placeholder);
    return parsed.arg != .none or parsed.width == .named or parsed.precision == .named;
}

/// Whether `print` formats every value of `T` from the value alone, so a
/// comptime value of it can be formatted at compile time. A pointer, slice or
/// aggregate is not: its output may read memory, or an address, that is only
/// known at run time. Nor is a type with a `format` method, which `{f}` runs:
/// of the kinds folded here only an enum can declare one.
fn folds(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .comptime_int, .float, .comptime_float, .bool, .enum_literal, .error_set, .null, .void, .type => true,
        .@"enum" => !@hasDecl(T, "format"),
        .optional => |optional| folds(optional.child),
        else => false,
    };
}

/// Whether a comptime value of `T` that does not fold is printed at run time
/// from a constant copy: a pointer, or an optional pointer.
fn defers(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |optional| @typeInfo(optional.child) == .pointer,
        else => false,
    };
}

/// Splits `format` the way `print` parses it: one piece per runtime or
/// deferred comptime argument, carrying the literal before it, and one for the
/// trailing literal. A comptime argument that `folds` is formatted into the
/// literal; one that `defers` is printed at run time from a constant copy.
/// Returns null when the pieces cannot express the format: an argument out of
/// order, a malformed format, which `print` then rejects, or a comptime
/// argument that neither folds nor defers.
fn split(comptime format: []const u8, comptime Args: type) ?[]const Piece {
    comptime {
        @setEvalBranchQuota(@as(comptime_int, format.len) * 1000 + 1000);
        const info = @typeInfo(Args).@"struct";
        var result: []const Piece = &.{};
        var literal: []const u8 = "";
        var argument = 0;
        var i = 0;
        while (true) {
            const start = i;
            while (i < format.len and format[i] != '{' and format[i] != '}') : (i += 1) {}
            if (i + 1 < format.len and format[i + 1] == format[i]) {
                literal = literal ++ format[start .. i + 1];
                i += 2;
                continue;
            }
            literal = literal ++ format[start..i];
            if (i >= format.len) break;
            if (format[i] == '}') return null;
            i += 1;
            const begin = i;
            while (i < format.len and format[i] != '}') : (i += 1) {}
            if (i >= format.len) return null;
            const placeholder = format[begin..i];
            i += 1;
            if (reorders(placeholder) or argument >= info.field_names.len) return null;
            const T = info.field_types[argument];
            const attrs = info.field_attrs[argument];
            const name = info.field_names[argument];
            argument += 1;
            if (attrs.@"comptime") {
                const value = attrs.defaultValue(T).?;
                if (folds(T)) {
                    literal = literal ++ std.fmt.comptimePrint("{" ++ placeholder ++ "}", .{value});
                    continue;
                }
                if (!defers(T)) return null;
                const constant: *const anyopaque = @ptrCast(&struct {
                    const copy: T = value;
                }.copy);
                result = result ++ [_]Piece{.{ .literal = literal, .offset = 0, .constant = constant, .print = print_value(T, placeholder) }};
                literal = "";
                continue;
            }
            result = result ++ [_]Piece{.{ .literal = literal, .offset = @offsetOf(Args, name), .print = print_value(T, placeholder) }};
            literal = "";
        }
        if (argument != info.field_names.len) return null;
        return result ++ [_]Piece{.{ .literal = literal, .offset = 0, .print = null }};
    }
}

/// Run-time memory that comptime-known pointers in the tests below refer to.
var test_handle: u32 = 0x1234;
var test_bytes = [_]u8{ 'a', 'b', 'c', 'd' };
const test_slice: []const u8 = &test_bytes;

test "comptime pointers to run-time memory print as print does" {
    // The pointers are comptime-known, the memory they point to is not.
    test_bytes[0] = runtime(@as(u8, 'z'));
    test_handle = runtime(@as(u32, 0xbeef));
    try expect_split("q: {*}", .{&test_handle}, 1);
    try expect_split("q: {any}", .{&test_handle}, 1);
    try expect_split("{s}", .{&test_bytes}, 1);
    try expect_split("{x}", .{&test_bytes}, 1);
    try expect_split("{any}", .{&test_bytes}, 1);
    try expect_split("{*}", .{&test_bytes}, 1);
    try expect_split("{s}", .{test_slice}, 1);
    try expect_split("{x}", .{test_slice}, 1);
    try expect_split("{any}", .{test_slice}, 1);
    try expect_split("{*}", .{test_slice}, 1);
    try expect_split("{s}", .{test_bytes[1..3]}, 1);
    try expect_split("{?*}", .{@as(?*u32, &test_handle)}, 1);
    try expect_split("a={d} s={s} b={d}|", .{ 5, test_slice, 6 }, 1);
}

test "a comptime aggregate prints the whole format as print does" {
    const Holder = struct { handle: *u32 };
    const args = .{ 1, Holder{ .handle = &test_handle }, [2]u8{ 3, 4 } };
    try std.testing.expect(comptime split("{d} {any} {any}", @TypeOf(args)) == null);
    try expect_same("{d} {any} {any}", args);
}

fn expect_same(comptime format: []const u8, args: anytype) !void {
    var expected_buffer: [512]u8 = undefined;
    var expected: Writer = .fixed(&expected_buffer);
    try expected.print(format, args);
    var actual_buffer: [512]u8 = undefined;
    var actual: Writer = .fixed(&actual_buffer);
    try actual.print("{f}", .{message(format, &args)});
    try std.testing.expectEqualStrings(expected.buffered(), actual.buffered());
}

/// Checks that `format` with `args` is split, with one printing piece per
/// runtime or deferred comptime argument.
fn expect_split(comptime format: []const u8, args: anytype, runtime_args: usize) !void {
    const split_pieces = comptime split(format, @TypeOf(args)) orelse return error.TestExpectedSplit;
    try std.testing.expectEqual(runtime_args + 1, split_pieces.len);
    try expect_same(format, args);
}

/// Returns `value` as a runtime value, so a tuple holding it has a runtime field.
fn runtime(value: anytype) @TypeOf(value) {
    var copy = value;
    _ = &copy;
    return copy;
}

test "integers print as print does" {
    inline for (.{ u8, u16, u32, u64, i8, i16, i32, i64, usize, u1, u3, i7, u24 }) |T| {
        const values = [_]T{ std.math.minInt(T), std.math.maxInt(T), 0, 1, @intCast(@min(std.math.maxInt(T), 100)) };
        for (values) |value| {
            const narrow = runtime(@as(u8, 7));
            try expect_split("value={d} narrow={d} hex={x} pad={d:0>6} wide={d:>12}|", .{ value, narrow, value, value, value }, 5);
            try expect_split("{}", .{value}, 1);
        }
    }
}

test "strings, enums, optionals, booleans and errors print as print does" {
    const Mode = enum { idle, rx_hold };
    const name = runtime(@as([]const u8, "association"));
    const zero = runtime(@as([:0]const u8, "stage"));
    const mode = runtime(Mode.rx_hold);
    const some = runtime(@as(?u32, 42));
    const none = runtime(@as(?u32, null));
    const flag = runtime(true);
    const failure = runtime(@as(anyerror, error.Timeout));
    const array = runtime([3]u8{ 1, 2, 3 });
    try expect_split("name={s} zero={s} mode={t} some={?d} none={?d} flag={} err={t} any={any}", .{ name, zero, mode, some, none, flag, failure, array }, 8);
    try expect_split("{s:<16}|{s:^9}|", .{ name, zero }, 2);
    try expect_split("{x}", .{name}, 1);
}

test "every placeholder form the firmware logs prints as print does" {
    const Mode = enum { idle, rx_hold };
    const Custom = struct {
        id: u16,
        pub fn format(self: @This(), output: *Writer) Writer.Error!void {
            try output.print("custom#{d}", .{self.id});
        }
    };
    const byte = runtime(@as(u8, 0x0a));
    const word = runtime(@as(u32, 0xdeadbeef));
    const some = runtime(@as(?u8, 0x7f));
    const none = runtime(@as(?u8, null));
    const some_mode = runtime(@as(?Mode, .idle));
    const some_name = runtime(@as(?[]const u8, "ap"));
    const ratio = runtime(@as(f32, 12.3456));
    const optional_ratio = runtime(@as(?f64, 0.75));
    const pointer = runtime(@as(*const u32, @ptrFromInt(0x40800010)));
    const custom = runtime(Custom{ .id = 7 });
    const letter = runtime(@as(u8, 'Z'));
    try expect_split(
        "{x:0>2} {X} {X:0>2} {x:0>4} {x:0>8} {?} {?} {?t} {c} {?x} {*} {f} {d:.2} {?s} {:<5}| {d:0>6} {d:0.2} {?d:.1} {?d}",
        .{ byte, word, byte, word, word, some, none, some_mode, letter, some, pointer, custom, ratio, some_name, byte, word, ratio, optional_ratio, none },
        19,
    );
}

test "literals and braces print as print does" {
    const value = runtime(@as(u32, 9));
    try expect_split("", .{}, 0);
    try expect_split("plain line", .{}, 0);
    try expect_split("{{escaped}} {d} }}{{", .{value}, 1);
    try expect_split("{d}{d}", .{ value, value }, 2);
    try expect_split("{d}trailing", .{value}, 1);
}

test "comptime scalars are formatted into the literal, comptime pointers at run time" {
    const value = runtime(@as(u16, 300));
    try expect_split("a={d} b={s} c={d} d={d}", .{ 5, "text", value, @as(u8, 2) }, 2);
    const Mode = enum { idle, rx_hold };
    try expect_split("m={t} n={?d} f={} e={t} l={t}", .{ Mode.rx_hold, @as(?u8, null), false, error.Timeout, .literal }, 0);
    const fixed: u32 = 77;
    try expect_split("e={d} f={x}", .{ fixed, std.math.maxInt(u64) }, 0);
}

test "a comptime enum with a format method prints the whole format as print does" {
    const Stage = enum {
        idle,
        rx_hold,
        pub fn format(self: @This(), output: *Writer) Writer.Error!void {
            // Reads run-time memory, so it can only run at run time.
            try output.print("stage:{t}@{x}", .{ self, test_handle });
        }
    };
    const value = runtime(@as(u8, 3));
    test_handle = runtime(@as(u32, 0xbeef));
    try std.testing.expect(comptime split("{f} {d}", @TypeOf(.{ Stage.rx_hold, value })) == null);
    try std.testing.expect(comptime split("{?f} {d}", @TypeOf(.{ @as(?Stage, .idle), value })) == null);
    try expect_same("{f} {d}", .{ Stage.rx_hold, value });
    try expect_same("{?f} {d}", .{ @as(?Stage, .idle), value });
    try expect_same("{t} {d}", .{ Stage.rx_hold, value });
}

test "positional, named and argument widths print the whole format" {
    const value = runtime(@as(u32, 17));
    const width = runtime(@as(usize, 5));
    try expect_same("{1d} {0d}", .{ value, width });
    try expect_same("{d:>[1]}|", .{ value, width });
    try expect_same("{[v]d}", .{ .v = value });
    try std.testing.expect(comptime split("{1d} {0d}", @TypeOf(.{ value, width })) == null);
    try std.testing.expect(comptime split("{d:>[1]}|", @TypeOf(.{ value, width })) == null);
    try std.testing.expect(comptime split("{[v]d}", @TypeOf(.{ .v = value })) == null);
}

test "a full writer fails as print does" {
    const value = runtime(@as(u64, 123456789));
    var expected_buffer: [8]u8 = undefined;
    var expected: Writer = .fixed(&expected_buffer);
    const expected_result = expected.print("value={d} end", .{value});
    var actual_buffer: [8]u8 = undefined;
    var actual: Writer = .fixed(&actual_buffer);
    const actual_result = actual.print("{f}", .{message("value={d} end", &.{value})});
    try std.testing.expectEqual(expected_result, actual_result);
    try std.testing.expectEqualStrings(expected.buffered(), actual.buffered());
}
