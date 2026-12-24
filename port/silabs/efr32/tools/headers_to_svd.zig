//! Converts the active declarations and macros from Zig’s C preprocessor into CMSIS-SVD.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const geometry = @import("geometry");
const write_only = @import("access").write_only;
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
const starts = std.mem.startsWith;
const ends = std.mem.endsWith;
const trim = std.mem.trim;
const whitespace = " \t\r\n";
const part_header = "efr32mg24b220f1536im48.h";
const part = "EFR32MG24B220F1536IM48";

const Access = enum {
    @"read-only",
    @"write-only",
    @"read-write",
};

const Member = struct {
    name: []const u8,
    offset: u32,
    count: u32,
    stride: u32,
    array: bool,
    location: Location,
    kind: union(enum) {
        reserved,
        register: Access,
        cluster: []const u8,
    },
};

const Layout = struct {
    members: []const Member,
    size: u32,
    used: bool = false,
    has_aliases: bool,
};

const Define = struct {
    name: []const u8,
    value: []const u8,
    location: ?Location = null,
};

const Register = struct {
    reset: u32,
    location: Location,
    macros: std.ArrayList(Define) = .empty,
    used: bool = false,
};

const Peripheral = struct {
    name: []const u8,
    type_name: []const u8,
    base: u32,
    timer_width: ?u32 = null,
};

const Interrupt = struct {
    name: []const u8,
    value: i32,
};

const Model = struct {
    arena: Allocator,
    layouts: std.StringArrayHashMapUnmanaged(Layout) = .empty,
    registers: std.StringArrayHashMapUnmanaged(Register) = .empty,
    gpio_pins: ?[4]u32 = null,
    alias_types: std.StringHashMapUnmanaged(Location) = .empty,
    field_macros: std.ArrayList(Define) = .empty,

    fn parse_register_line(model: *Model, line: []const u8, lines: *Lines) !void {
        if (starts(u8, line, "typedef struct ")) return model.parse_layout(line, lines);
        var def = (try get_define(line)) orelse return invalid(line);
        def.location = lines.location;
        if (is_guard_marker(lines.location.file, def)) return;
        if (def.value.len == 0 and ends(u8, def.name, "_HAS_SET_CLEAR")) {
            const name = try remove_suffix(def.name, "_HAS_SET_CLEAR");
            const flag = try model.alias_types.getOrPut(model.arena, name);
            if (flag.found_existing) return invalid(line);
            flag.value_ptr.* = lines.location;
            return;
        }
        if (starts(u8, def.name, "_") and ends(u8, def.name, "_RESETVALUE")) {
            const key = def.name[0 .. def.name.len - "_RESETVALUE".len];
            const entry = try model.registers.getOrPut(model.arena, key);
            if (entry.found_existing) return invalid(line);
            entry.value_ptr.* = .{ .reset = try number(def.value), .location = lines.location };
        } else if (eq(def.name, "GPIO_PORT_INDEX") or eq(def.name, "GPIO_PORTA") or
            eq(def.name, "GPIO_PORTB") or eq(def.name, "GPIO_PORTC") or eq(def.name, "GPIO_PORTD"))
        {
            // Series-wide GPIO pin-to-port constants, outside the register declarations.
            _ = try number(def.value);
        } else {
            try model.field_macros.append(model.arena, def);
        }
    }

    fn attach_field_macros(model: *Model) !void {
        for (model.field_macros.items) |def| {
            errdefer if (def.location) |loc| loc.report();
            // Use the longest register prefix, including for macros from
            // fragments included separately from their register definitions.
            const name = if (starts(u8, def.name, "_")) def.name else try std.fmt.allocPrint(model.arena, "_{s}", .{def.name});
            var end = name.len;
            while (std.mem.lastIndexOfScalar(u8, name[0..end], '_')) |split| {
                end = split;
                if (model.registers.getPtr(name[0..end])) |reg| {
                    try reg.macros.append(model.arena, def);
                    break;
                }
            } else return invalid(def.name);
        }
    }

    fn parse_layout(model: *Model, first: []const u8, lines: *Lines) !void {
        const tag = trim(u8, first["typedef struct ".len..], whitespace);
        if (!ends(u8, tag, "{") or !identifier(trim(u8, tag[0 .. tag.len - 1], whitespace))) return invalid(first);

        var members: std.ArrayList(Member) = .empty;
        var offset: u32 = 0;
        while (try lines.next()) |line| {
            if (starts(u8, line, "}")) {
                const name = trim(u8, try remove_suffix(line[1..], "_TypeDef;"), whitespace);
                if (!identifier(name) or model.layouts.contains(name)) return invalid(line);
                const base = try check_aliases(members.items);
                try model.layouts.put(model.arena, name, .{ .members = base, .size = offset, .has_aliases = base.len != members.items.len });
                return;
            }

            var tokens = std.mem.tokenizeAny(u8, try remove_suffix(line, ";"), whitespace);
            const qualifier = tokens.next() orelse return invalid(line);
            const access: ?Access = if (eq(qualifier, "__IM")) .@"read-only" else if (eq(qualifier, "__OM")) .@"write-only" else if (eq(qualifier, "__IOM")) .@"read-write" else null;
            const type_name = if (access != null) tokens.next() orelse return invalid(line) else qualifier;
            const declarator = tokens.next() orelse return invalid(line);
            if (tokens.next() != null) return invalid(line);

            const bracket = std.mem.indexOfScalar(u8, declarator, '[') orelse declarator.len;
            const name = declarator[0..bracket];
            if (!identifier(name)) return invalid(line);
            const count = if (bracket == declarator.len) 1 else try number(try remove_suffix(declarator[bracket + 1 ..], "]"));
            if (count == 0) return invalid(line);
            for (members.items) |member| if (eq(member.name, name)) return invalid(line);

            var member: Member = .{ .name = name, .offset = offset, .count = count, .stride = 4, .array = bracket != declarator.len, .location = lines.location, .kind = .reserved };
            if (eq(type_name, "uint32_t")) {
                if (access) |a| {
                    member.kind = .{ .register = a };
                } else if (!starts(u8, name, "RESERVED")) {
                    return invalid(line);
                }
            } else {
                const nested = try remove_suffix(type_name, "_TypeDef");
                if (access != null) return invalid(line);
                const layout = model.layouts.get(nested) orelse return invalid(line);
                member.kind = .{ .cluster = nested };
                member.stride = layout.size;
            }
            const bytes = try std.math.mul(u32, count, member.stride);
            offset = try std.math.add(u32, offset, bytes);
            try members.append(model.arena, member);
        }
        return error.UnterminatedStruct;
    }

    fn emit_layout(model: *Model, writer: *Writer, type_name: []const u8, indent: usize, width: ?u32, instance: []const u8) anyerror!void {
        const layout = model.layouts.getPtr(type_name) orelse return invalid(type_name);
        layout.used = true;
        for (layout.members) |member| {
            switch (member.kind) {
                .reserved => {},
                .cluster => |nested| {
                    const child = model.layouts.getPtr(nested) orelse return invalid(nested);
                    child.used = true;
                    for (child.members) |item| {
                        if (item.kind != .reserved) break;
                    } else continue;

                    // The part header specifies different pin counts for these
                    // C array elements. A homogeneous SVD array would expose
                    // MODEH and nonexistent pins on ports B and D.
                    if (eq(nested, "GPIO_PORT")) {
                        const pins = model.gpio_pins orelse return error.MissingGpioGeometry;
                        if (member.count != pins.len) return invalid(member.name);
                        for (pins, 0..) |pin_count, index| {
                            var port = member;
                            port.name = try std.fmt.allocPrint(model.arena, "{s}{d}", .{ member.name, index });
                            port.offset += @as(u32, @intCast(index)) * member.stride;
                            port.count = 1;
                            port.array = false;
                            try model.emit_cluster(writer, port, nested, indent, pin_count, instance);
                        }
                    } else {
                        try model.emit_cluster(writer, member, nested, indent, width, instance);
                    }
                },
                .register => |access| {
                    const key = try register_key(model.arena, type_name, member.name);
                    const reg = model.registers.getPtr(key) orelse {
                        member.location.report();
                        return invalid(key);
                    };
                    reg.used = true;
                    errdefer reg.location.report();
                    if (excluded(instance, key, null, null) or
                        (eq(type_name, "GPIO_PORT") and eq(member.name, "MODEH") and width.? <= 8))
                    {
                        var discard: Writer.Discarding = .init(&.{});
                        try model.emit_fields(&discard.writer, key, reg.macros.items, 0, 32, instance);
                        continue;
                    }
                    try writer.splatByteAll(' ', indent);
                    try writer.writeAll("<register>\n");
                    try emit_member(writer, member, indent + 2);
                    try writer.splatByteAll(' ', indent + 2);
                    const corrected_access: Access = for (write_only) |name| {
                        if (eq(key, name)) break .@"write-only";
                    } else access;
                    try writer.print("<access>{s}</access><resetValue>0x{X}</resetValue>\n", .{ @tagName(corrected_access), reg.reset });
                    const field_limit: u32 = if (width) |n| limit: {
                        if (eq(type_name, "GPIO_PORT")) {
                            if (eq(member.name, "MODEL")) break :limit @as(u32, @min(n, 8)) * 4;
                            if (eq(member.name, "MODEH")) break :limit (n - 8) * 4;
                            if (eq(member.name, "DOUT") or eq(member.name, "DIN")) break :limit n;
                        }
                        if (eq(type_name, "TIMER") and (eq(member.name, "TOP") or eq(member.name, "TOPB") or eq(member.name, "CNT"))) break :limit n;
                        if (eq(type_name, "TIMER_CC") and (eq(member.name, "OC") or eq(member.name, "OCB") or
                            eq(member.name, "ICF") or eq(member.name, "ICOF"))) break :limit n;
                        break :limit 32;
                    } else 32;
                    try model.emit_fields(writer, key, reg.macros.items, indent + 2, field_limit, instance);
                    try writer.splatByteAll(' ', indent);
                    try writer.writeAll("</register>\n");
                },
            }
        }
    }

    fn emit_cluster(model: *Model, writer: *Writer, member: Member, type_name: []const u8, indent: usize, width: ?u32, instance: []const u8) anyerror!void {
        try writer.splatByteAll(' ', indent);
        try writer.writeAll("<cluster>\n");
        try emit_member(writer, member, indent + 2);
        try model.emit_layout(writer, type_name, indent + 2, width, instance);
        try writer.splatByteAll(' ', indent);
        try writer.writeAll("</cluster>\n");
    }

    fn emit_fields(model: *Model, writer: *Writer, key: []const u8, macros: []const Define, indent: usize, field_limit: u32, instance: []const u8) !void {
        var definitions: std.StringArrayHashMapUnmanaged(Define) = .empty;
        for (macros) |def| {
            errdefer if (def.location) |loc| loc.report();
            const entry = try definitions.getOrPut(model.arena, def.name);
            if (entry.found_existing) return invalid(def.name);
            entry.value_ptr.* = def;
        }

        const reg_mask_name = try std.fmt.allocPrint(model.arena, "{s}_MASK", .{key});
        const mask = try number((definitions.fetchOrderedRemove(reg_mask_name) orelse return invalid(key)).value.value);

        const Field = struct { prefix: []const u8, shift: u5, bits: u32, values: std.ArrayList(Define) = .empty };
        var fields: std.ArrayList(Field) = .empty;
        var covered: u32 = 0;
        for (definitions.keys(), definitions.values()) |name, def| {
            errdefer if (def.location) |loc| loc.report();
            if (!starts(u8, name, key) or !ends(u8, name, "_SHIFT")) continue;
            const prefix = try remove_suffix(name, "_SHIFT");
            if (prefix.len <= key.len + 1 or prefix[key.len] != '_') return invalid(name);
            const shift = std.math.cast(u5, try number(def.value)) orelse return invalid(name);
            const mask_name = try std.fmt.allocPrint(model.arena, "{s}_MASK", .{prefix});
            const bits = try number((definitions.get(mask_name) orelse return invalid(mask_name)).value);
            const unshifted = bits >> shift;
            if (bits == 0 or (unshifted << shift) != bits or unshifted & 1 == 0 or
                unshifted & (unshifted +% 1) != 0 or covered & bits != 0)
                return invalid(mask_name);
            covered |= bits;
            try fields.append(model.arena, .{ .prefix = prefix, .shift = shift, .bits = bits });
        }
        const gap: u32 = for (geometry.mask_gaps) |entry| {
            if (eq(key, entry[0])) break entry[1];
        } else 0;
        if (covered & ~mask != 0 or mask & ~covered != gap) return invalid(key);

        for (definitions.keys(), definitions.values()) |name, def| {
            errdefer if (def.location) |loc| loc.report();
            const expression = def.value;
            const raw = starts(u8, name, "_");
            const prefixed_name = if (raw) name else try std.fmt.allocPrint(model.arena, "_{s}", .{name});
            var best: ?*Field = null;
            for (fields.items) |*field| {
                if (starts(u8, prefixed_name, field.prefix) and
                    (prefixed_name.len == field.prefix.len or prefixed_name[field.prefix.len] == '_') and
                    (best == null or field.prefix.len > best.?.prefix.len)) best = field;
            }
            const field = best orelse return invalid(name);
            const suffix = prefixed_name[field.prefix.len..];
            if (raw) {
                if (eq(suffix, "_SHIFT") or eq(suffix, "_MASK")) continue;
                if (suffix.len < 2 or !identifier(suffix[1..])) return invalid(name);
                const value = try number(expression);
                if (value > field.bits >> field.shift) return invalid(name);
                // The SDK's DEFAULT is often an alias of a named operating mode.
                // Emit named modes first so downstream tools that de-duplicate
                // encodings keep their useful names.
                const item: Define = .{ .name = suffix[1..], .value = expression };
                if (field.values.getLastOrNull()) |last| {
                    if (eq(last.name, "DEFAULT") and !eq(item.name, "DEFAULT")) {
                        try field.values.insert(model.arena, field.values.items.len - 1, item);
                        continue;
                    }
                }
                try field.values.append(model.arena, item);
            } else {
                const body = try parenthesized(expression);
                var shift = std.mem.splitSequence(u8, body, "<<");
                const lhs = trim(u8, shift.first(), whitespace);
                const rhs = trim(u8, shift.next() orelse return invalid(name), whitespace);
                if (shift.next() != null or try number(rhs) != field.shift) return invalid(name);
                if (suffix.len == 0) {
                    if (try number(lhs) != 1 or @popCount(field.bits) != 1) return invalid(name);
                } else if (!std.mem.eql(u8, lhs, prefixed_name) or !definitions.contains(lhs)) return invalid(name);
            }
        }

        var wrote_fields = false;
        for (fields.items) |field| {
            const name = field.prefix[key.len + 1 ..];
            if (field.shift >= field_limit or excluded(instance, key, name, null)) continue;
            if (!wrote_fields) {
                try writer.splatByteAll(' ', indent);
                try writer.writeAll("<fields>\n");
                wrote_fields = true;
            }
            const bits = @min(@popCount(field.bits), field_limit - field.shift);
            try writer.splatByteAll(' ', indent + 2);
            try writer.print("<field><name>{s}</name><bitOffset>{d}</bitOffset><bitWidth>{d}</bitWidth>", .{
                name, field.shift, bits,
            });
            var wrote_values = false;
            for (field.values.items) |value| {
                if (excluded(instance, key, name, value.name)) continue;
                const encoding = try number(value.value);
                if (bits < 32 and encoding >= @as(u32, 1) << @as(u5, @intCast(bits))) return invalid(value.name);
                if (!wrote_values) {
                    try writer.writeAll("<enumeratedValues>\n");
                    wrote_values = true;
                }
                try writer.splatByteAll(' ', indent + 4);
                try writer.print("<enumeratedValue><name>{s}</name><value>0x{X}</value></enumeratedValue>\n", .{ value.name, encoding });
            }
            if (wrote_values) {
                try writer.splatByteAll(' ', indent + 2);
                try writer.writeAll("</enumeratedValues>");
            }
            try writer.writeAll("</field>\n");
        }
        if (wrote_fields) {
            try writer.splatByteAll(' ', indent);
            try writer.writeAll("</fields>\n");
        }
    }
};

fn invalid(context: []const u8) error{UnsupportedHeader} {
    std.log.debug("Unsupported SDK declaration: {s}", .{context});
    return error.UnsupportedHeader;
}

fn identifier(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

fn remove_suffix(text: []const u8, suffix: []const u8) ![]const u8 {
    if (!ends(u8, text, suffix)) return invalid(text);
    return text[0 .. text.len - suffix.len];
}

fn number(text: []const u8) !u32 {
    var digits = text;
    // The SDK emits decimal or hexadecimal unsigned constants.
    if (ends(u8, digits, "UL")) digits = digits[0 .. digits.len - 2] else if (ends(u8, digits, "U")) digits = digits[0 .. digits.len - 1];
    const hex = starts(u8, digits, "0x") or starts(u8, digits, "0X");
    const base: u8 = if (hex) 16 else if (digits.len > 1 and digits[0] == '0') 8 else 10;
    const body = if (hex) digits[2..] else digits;
    for (body) |c| {
        _ = std.fmt.charToDigit(c, base) catch return invalid(text);
    }
    return std.fmt.parseInt(u32, body, base) catch return invalid(text);
}

fn parenthesized(text: []const u8) ![]const u8 {
    if (!starts(u8, text, "(")) return invalid(text);
    return remove_suffix(text[1..], ")");
}

const Location = struct {
    file: []const u8,
    line: usize = 0,

    fn report(loc: Location) void {
        // Test cases assert errors for deliberately malformed headers.
        if (!@import("builtin").is_test) std.log.err("{s}:{d}: invalid SDK input", .{ loc.file, loc.line });
    }
};

const Lines = struct {
    input: std.mem.SplitIterator(u8, .scalar),
    location: Location,
    directory: []const u8 = "",
    allocator: ?Allocator = null,
    stub: []const u8 = "",
    device_file: bool = false,
    current_file: []const u8,

    fn init(source: []const u8, filename: []const u8) Lines {
        return .{ .input = std.mem.splitScalar(u8, source, '\n'), .location = .{ .file = filename }, .current_file = filename };
    }

    fn from_preprocessor(arena: Allocator, source: []const u8, directory: []const u8, stub: []const u8) !Lines {
        var lines = init(source, "<preprocessor output>");
        lines.allocator = arena;
        lines.directory = try std.fs.path.resolveAlloc(arena, &.{directory});
        lines.stub = try std.fs.path.resolveAlloc(arena, &.{stub});
        return lines;
    }

    fn next(lines: *Lines) !?[]const u8 {
        while (lines.input.next()) |raw| {
            const line = trim(u8, raw, whitespace);
            if (starts(u8, line, "# ")) {
                const split = std.mem.indexOfScalar(u8, line[2..], ' ') orelse return line;
                const line_number = std.fmt.parseInt(usize, line[2..][0..split], 10) catch return line;
                const path = line[(split + 3)..];
                if (!starts(u8, path, "\"")) return line;
                const end = std.mem.indexOfScalarPos(u8, path, 1, '"') orelse return line;
                lines.current_file = path[1..end];
                lines.location = .{ .file = std.fs.path.basename(lines.current_file), .line = line_number -| 1 };
                if (lines.allocator) |arena| {
                    if (!starts(u8, lines.current_file, "<")) {
                        lines.current_file = try std.fs.path.resolveAlloc(arena, &.{lines.current_file});
                        lines.device_file = under_directory(lines.directory, lines.current_file);
                    } else lines.device_file = false;
                }
                continue;
            }
            lines.location.line += 1;
            if (line.len == 0) continue;
            if (lines.allocator == null or lines.device_file) return line;
            if (eq(lines.current_file, lines.stub) or eq(lines.current_file, "<built-in>") or
                eq(lines.current_file, "<command line>")) continue;
            if (starts(u8, line, "#define ") or starts(u8, line, "#undef ") or
                starts(u8, line, "typedef struct") or std.mem.indexOf(u8, line, "_TypeDef") != null)
                return invalid(line);
        }
        return null;
    }
};

fn under_directory(directory: []const u8, path: []const u8) bool {
    var dir = std.fs.path.componentIterator(directory);
    var file = std.fs.path.componentIterator(path);
    if (!eq(dir.root() orelse "", file.root() orelse "")) return false;
    while (dir.next()) |component| {
        const candidate = file.next() orelse return false;
        if (!eq(component.name, candidate.name)) return false;
    }
    return file.next() != null;
}

fn is_guard_marker(file: []const u8, def: Define) bool {
    if (def.value.len != 0) return false;
    if (eq(file, "efr32mg24_gpio_port.h")) return eq(def.name, "GPIO_PORT_H");
    if (file.len != def.name.len) return false;
    for (file, def.name) |c, upper| {
        if ((if (c == '.') @as(u8, '_') else std.ascii.toUpper(c)) != upper) return false;
    }
    return true;
}

fn excluded(instance: []const u8, key: []const u8, field: ?[]const u8, mode: ?[]const u8) bool {
    for (geometry.exclusions) |entry| {
        if (eq(instance, entry.instance) and eq(key, entry.register) and
            same_optional(field, entry.field) and same_optional(mode, entry.mode)) return true;
    }
    return false;
}

fn same_optional(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |name| return b != null and eq(name, b.?);
    return b == null;
}

fn word_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn compact(arena: Allocator, text: []const u8) ![]const u8 {
    const output = try arena.alloc(u8, text.len);
    var len: usize = 0;
    for (text, 0..) |byte, index| {
        if (std.ascii.isWhitespace(byte)) continue;
        // Whitespace may surround punctuation, but cannot join identifier
        // or number tokens when checking a directive's spelling.
        if (len != 0 and std.ascii.isWhitespace(text[index - 1])) {
            const prev = output[len - 1];
            if ((word_byte(byte) and word_byte(prev)) or
                (byte == '=' and (prev == '=' or prev == '!'))) return invalid(text);
        }
        output[len] = byte;
        len += 1;
    }
    return output[0..len];
}

const Definitions = std.StringHashMapUnmanaged([]const u8);

fn validate_selector(arena: Allocator, first: []const u8, defs: Definitions, pointers: Definitions) !void {
    const open = std.mem.indexOfScalar(u8, first, '(') orelse return invalid(first);
    if (!identifier(first[0..open])) return invalid(first);
    const signature = first[open..];
    if (!starts(u8, signature, "(n)") and !starts(u8, signature, "(ref)")) return invalid(first);
    var text = try compact(arena, signature);
    const reverse = starts(u8, text, "(ref)");
    text = text[if (reverse) @as(usize, 5) else @as(usize, 3)..];
    if (!starts(u8, text, "(")) return invalid(first);
    text = try remove_suffix(text[1..], if (reverse) "-1)" else "0x0UL)");
    var branches = std.mem.splitScalar(u8, text, ':');
    var index: u32 = 0;
    while (branches.next()) |branch| {
        if (branch.len == 0 and branches.peek() == null) break;
        const sep = std.mem.indexOfScalar(u8, branch, '?') orelse return invalid(first);
        const condition = branch[0..sep];
        const result = branch[sep + 1 ..];
        if (reverse) {
            const prefix = "((ref)==";
            if (!starts(u8, condition, prefix)) return invalid(first);
            const ref = try remove_suffix(condition[prefix.len..], ")");
            if (!pointers.contains(ref) or try number(result) != index) return invalid(first);
        } else {
            const prefix = "((n)==";
            if (!starts(u8, condition, prefix) or
                try number(try remove_suffix(condition[prefix.len..], ")")) != index) return invalid(first);
            if (!defs.contains(result) and !pointers.contains(result)) return invalid(first);
        }
        index += 1;
    }
    if (index == 0 or !ends(u8, text, ":")) return invalid(first);
}

fn get_define(line: []const u8) !?Define {
    if (!starts(u8, line, "#define ")) return null;
    return try parse_define(line["#define ".len..]);
}

fn parse_define(line: []const u8) !Define {
    var tokens = std.mem.tokenizeAny(u8, line, whitespace);
    const name = tokens.next() orelse return invalid(line);
    if (!identifier(name) or std.ascii.isDigit(name[0])) return invalid(line);
    return .{ .name = name, .value = trim(u8, tokens.rest(), whitespace) };
}

fn same_kind(a: @FieldType(Member, "kind"), b: @FieldType(Member, "kind")) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .reserved => true,
        .cluster => |name| eq(name, b.cluster),
        .register => |access| access == b.register,
    };
}

fn check_aliases(members: []const Member) ![]const Member {
    const window = 0x1000;
    const first_alias = for (members, 0..) |member, index| {
        if (member.offset >= window and member.kind != .reserved) break index;
    } else return members;
    const base = members[0..first_alias];
    const suffixes = [_][]const u8{ "_SET", "_CLR", "_TGL" };
    var next = first_alias;
    for (suffixes, 1..) |suffix, bank| {
        for (base) |member| {
            if (member.kind == .reserved) continue;
            while (next < members.len and members[next].kind == .reserved) : (next += 1) {}
            if (next == members.len) return error.IncompleteAliasBlock;
            const alias = members[next];
            if (alias.offset != member.offset + window * bank or alias.count != member.count or
                alias.stride != member.stride or alias.array != member.array or !same_kind(alias.kind, member.kind) or
                !ends(u8, alias.name, suffix) or !eq(alias.name[0 .. alias.name.len - suffix.len], member.name))
                return invalid(alias.name);
            next += 1;
        }
    }
    for (members[next..]) |member| if (member.kind != .reserved) return invalid(member.name);
    return base;
}

fn register_key(arena: Allocator, type_name: []const u8, name: []const u8) ![]const u8 {
    // The SDK does not use a uniform prefix for the C type and its bit macros.
    const renames = .{
        .{ "GPIO_PORT", "GPIO_P" },             .{ "IADC_CFG", "IADC" },            .{ "IADC_SCANTABLE", "IADC" },
        .{ "MAILBOX_MSGPTRS", "MAILBOX" },      .{ "SEMAILBOX_HOST", "SEMAILBOX" }, .{ "SEMAILBOX_APBSE", "SEMAILBOX" },
        .{ "SMU_CFGNS", "SMU" },                .{ "SYSCFG_CFGNS", "SYSCFG" },      .{ "DEVINFO_HFRCODPLLCAL", "DEVINFO" },
        .{ "DEVINFO_HFRCOEM23CAL", "DEVINFO" },
    };
    const prefix = inline for (renames) |entry| {
        if (eq(type_name, entry[0])) break entry[1];
    } else type_name;
    if (starts(u8, prefix, "GPIO_") and !eq(prefix, "GPIO_P") and ends(u8, prefix, "ROUTE"))
        return std.fmt.allocPrint(arena, "_{s}_{s}", .{ prefix[0 .. prefix.len - "ROUTE".len], name });
    if (starts(u8, prefix, "MVP_")) {
        const group = prefix["MVP_".len..];
        const stem = if (eq(group, "ARRAYST")) "ARRAY" else if (eq(group, "LOOPST")) "LOOP" else group;
        return std.fmt.allocPrint(arena, "_MVP_{s}{s}", .{ stem, name });
    }
    return std.fmt.allocPrint(arena, "_{s}_{s}", .{ prefix, name });
}

fn emit_member(writer: *Writer, member: Member, indent: usize) !void {
    if (member.array) {
        try writer.splatByteAll(' ', indent);
        try writer.print("<dim>{d}</dim><dimIncrement>0x{X}</dimIncrement>\n", .{ member.count, member.stride });
    }
    try writer.splatByteAll(' ', indent);
    try writer.print("<name>{s}{s}</name><addressOffset>0x{X}</addressOffset>\n", .{
        member.name, if (member.array) "[%s]" else "", member.offset,
    });
}

fn parse_pointer(def: Define) !struct { type_name: []const u8, base: []const u8 } {
    const body = try parenthesized(def.value);
    const cast_end = std.mem.indexOfScalar(u8, body, ')') orelse return invalid(def.name);
    const cast = try parenthesized(body[0 .. cast_end + 1]);
    const type_name = try remove_suffix(trim(u8, try remove_suffix(trim(u8, cast, whitespace), "*"), whitespace), "_TypeDef");
    const base = trim(u8, body[cast_end + 1 ..], whitespace);
    if (!identifier(type_name) or !identifier(base) or !ends(u8, base, "_BASE") or
        !eq(base[0 .. base.len - "_BASE".len], def.name)) return invalid(def.name);
    return .{ .type_name = type_name, .base = base };
}

fn expect_parameter(arena: Allocator, defs: Definitions, instance: []const u8, parameter: []const u8, expected: u32) !void {
    const key = try std.fmt.allocPrint(arena, "{s}_{s}", .{ instance, parameter });
    if (try number(defs.get(key) orelse return invalid(key)) != expected) return invalid(key);
}

fn physical_base(key: []const u8) bool {
    for ([_][]const u8{ "_S_BASE", "_NS_BASE", "_S_CFGNS_BASE", "_NS_CFGNS_BASE", "_S_HOST_BASE", "_NS_HOST_BASE" }) |suffix| {
        if (ends(u8, key, suffix)) return true;
    }
    return eq(key, "DEVINFO_BASE");
}

const PhysicalBinding = struct { name: []const u8, selected: bool };

fn physical_binding(pointer: []const u8) ?PhysicalBinding {
    for ([_]struct { secure: []const u8, ns: []const u8, name: []const u8, use_secure: bool }{
        .{ .secure = "SMU_S_CFGNS", .ns = "SMU_NS_CFGNS", .name = "SMU_CFGNS", .use_secure = true },
        .{ .secure = "SYSCFG_S_CFGNS", .ns = "SYSCFG_NS_CFGNS", .name = "SYSCFG_CFGNS", .use_secure = false },
        .{ .secure = "SEMAILBOX_S_HOST", .ns = "SEMAILBOX_NS_HOST", .name = "SEMAILBOX_HOST", .use_secure = true },
    }) |pair| {
        if (eq(pointer, pair.secure)) return .{ .name = pair.name, .selected = pair.use_secure };
        if (eq(pointer, pair.ns)) return .{ .name = pair.name, .selected = !pair.use_secure };
    }
    if (eq(pointer, "DEVINFO")) return .{ .name = pointer, .selected = true };
    if (ends(u8, pointer, "_NS")) {
        const name = pointer[0 .. pointer.len - 3];
        return .{ .name = name, .selected = !eq(name, "SMU") };
    }
    if (ends(u8, pointer, "_S")) {
        const name = pointer[0 .. pointer.len - 2];
        return .{ .name = name, .selected = eq(name, "SMU") };
    }
    return null;
}

fn generic_alias(base: []const u8, target: []const u8) bool {
    if (!ends(u8, base, "_BASE") or physical_base(base) or !physical_base(target)) return false;
    const binding = physical_binding(target[0 .. target.len - "_BASE".len]) orelse return false;
    return binding.selected and eq(binding.name, base[0 .. base.len - "_BASE".len]);
}

fn read_dma_descriptor(line: []const u8, lines: *Lines) !void {
    if (try get_define(line)) |def| {
        if (is_guard_marker(lines.location.file, def)) return;
    }
    // A RAM descriptor used by the SDK, outside the device register map.
    if (!eq(line, "typedef struct {")) return invalid(line);
    for ([_][]const u8{ "__IOM uint32_t CTRL;", "__IOM void * __IOM SRC;", "__IOM void * __IOM DST;", "__IOM void * __IOM LINK;", "} DMA_DESCRIPTOR_TypeDef;" }) |expected| {
        const actual = try lines.next() orelse return error.UnterminatedStruct;
        if (!eq(actual, expected)) return invalid(actual);
    }
}

fn read_route(arena: Allocator, routes: *Definitions, file: []const u8, line: []const u8) !void {
    const def = (try get_define(line)) orelse return invalid(line);
    if (is_guard_marker(file, def)) return;
    // SDK route encodings combine source and signal. Signal values depend
    // on the source, so these are route constants, not independent SVD modes.
    const name = if (starts(u8, def.name, "_")) def.name[1..] else def.name;
    if (!starts(u8, name, if (eq(file, "efr32mg24_prs_signals.h")) "PRS_" else "LDMAXBAR_")) return invalid(line);
    const body = if (starts(u8, def.value, "(")) try parenthesized(def.value) else def.value;
    if (starts(u8, def.name, "_")) {
        _ = try number(body);
    } else if (std.mem.indexOf(u8, body, " << ")) |i| {
        const raw = try std.fmt.allocPrint(arena, "_{s}", .{def.name});
        if (!eq(body[0..i], raw) or !routes.contains(raw) or try number(body[i + 4 ..]) >= 32) return invalid(line);
    } else {
        var operands = std.mem.splitSequence(u8, body, " | ");
        while (operands.next()) |operand| {
            if (!routes.contains(operand)) return invalid(line);
        }
    }
    if (routes.contains(def.name)) return invalid(line);
    try routes.put(arena, def.name, def.value);
}

/// The header's copyright and licence text, with LF line endings.
fn license_notice(arena: Allocator, source: []const u8) ![]const u8 {
    const last_line = " * 3. This notice may not be removed or altered from any source distribution.\n";
    const text = try std.mem.replaceOwned(u8, arena, source, "\r\n", "\n");
    const start = std.mem.indexOf(u8, text, " * <b>Copyright ") orelse return error.MissingLicense;
    const end = std.mem.indexOfPos(u8, text, start, last_line) orelse return error.MissingLicense;
    const notice = text[start .. end + last_line.len];
    // An XML comment cannot contain a double hyphen.
    if (std.mem.indexOf(u8, notice, "--") != null) return error.InvalidLicense;
    return notice;
}

test "the licence notice does not depend on the checkout's line endings" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const notice =
        \\ * <b>Copyright 2026</b>
        \\ * 3. This notice may not be removed or altered from any source distribution.
        \\
    ;
    const lf = "/*\n" ++ notice ++ " */\n";
    const crlf = try std.mem.replaceOwned(u8, arena.allocator(), lf, "\n", "\r\n");
    try std.testing.expectEqualStrings(notice, try license_notice(arena.allocator(), lf));
    try std.testing.expectEqualStrings(notice, try license_notice(arena.allocator(), crlf));
}

fn read_part(model: *Model, lines: *Lines, source: []const u8, sdk_version: []const u8, writer: *Writer) !void {
    errdefer lines.location.report();
    var defs: Definitions = .empty;
    var binding_names: Definitions = .empty;
    var pointers: std.ArrayList(Define) = .empty;
    var interrupts: std.ArrayList(Interrupt) = .empty;
    var in_irq = false;
    var irq_done = false;
    var routes: Definitions = .empty;

    while (try lines.next()) |line| {
        const file = lines.location.file;
        if (!eq(file, part_header)) {
            if (eq(file, "efr32mg24_dma_descriptor.h")) {
                try read_dma_descriptor(line, lines);
            } else if (eq(file, "efr32mg24_prs_signals.h") or eq(file, "efr32mg24_ldmaxbar_defines.h")) {
                try read_route(model.arena, &routes, file, line);
            } else {
                try model.parse_register_line(line, lines);
            }
            continue;
        }
        if (eq(line, "typedef enum IRQn{")) {
            if (in_irq or irq_done) return invalid(line);
            in_irq = true;
            continue;
        }
        if (in_irq) {
            if (eq(line, "} IRQn_Type;")) {
                in_irq = false;
                irq_done = true;
            } else {
                const equal = std.mem.indexOfScalar(u8, line, '=') orelse return invalid(line);
                const name = try remove_suffix(trim(u8, line[0..equal], whitespace), "_IRQn");
                if (!identifier(name)) return invalid(line);
                const literal = trim(u8, try remove_suffix(line[equal + 1 ..], ","), whitespace);
                const negative = starts(u8, literal, "-");
                const magnitude = try number(if (negative) literal[1..] else literal);
                const signed = std.math.cast(i32, magnitude) orelse return invalid(literal);
                const value = if (negative) -signed else signed;
                for (interrupts.items) |irq| {
                    if (irq.value == value or eq(irq.name, name)) return invalid(line);
                }
                try interrupts.append(model.arena, .{ .name = name, .value = value });
            }
            continue;
        }

        if (!starts(u8, line, "#define ")) return invalid(line);
        const replacement = line["#define ".len..];
        var words = std.mem.tokenizeAny(u8, replacement, whitespace);
        const word = words.next() orelse return invalid(line);
        if (std.mem.indexOfScalar(u8, word, '(') != null) {
            try validate_selector(model.arena, replacement, defs, binding_names);
            continue;
        }
        var def = try parse_define(replacement);
        def.location = lines.location;
        if (is_guard_marker(file, def)) continue;
        if (starts(u8, def.value, "((")) {
            const binding = try parse_pointer(def);
            if (!model.layouts.contains(binding.type_name) or binding_names.contains(def.name)) return invalid(line);
            if (!defs.contains(binding.base)) return invalid(binding.base);
            try binding_names.put(model.arena, def.name, binding.type_name);
            try pointers.append(model.arena, def);
            continue;
        }
        if (defs.contains(def.name)) return invalid(line);
        if (eq(def.name, "PART_NUMBER")) {
            if (!eq(def.value, "\"" ++ part ++ "\"")) return invalid(line);
        } else if (def.value.len == 0 and (ends(u8, def.name, "_PRESENT") or
            eq(def.name, "_SILICON_LABS_32B_SERIES_2") or eq(def.name, "_SILICON_LABS_32B_SERIES_2_CONFIG_4") or
            eq(def.name, "_SILICON_LABS_GECKO_INTERNAL_SDID_215") or
            (starts(u8, def.name, "EFR32MG24_") and ends(u8, def.name, "_H"))))
        {
            // SDK presence flags have no replacement text.
        } else if (identifier(def.value) and (std.ascii.isAlphabetic(def.value[0]) or def.value[0] == '_')) {
            // Object-like SDK feature and pin aliases, resolved after all definitions.
            if (ends(u8, def.name, "_BASE") and ends(u8, def.value, "_BASE")) return invalid(line);
        } else if (def.value.len != 0 and def.value[0] == '(') {
            const body = try parenthesized(def.value);
            if (!(generic_alias(def.name, body) and defs.contains(body)))
                _ = try number(body);
        } else {
            _ = try number(def.value);
        }
        try defs.put(model.arena, def.name, def.value);
    }
    try model.attach_field_macros();
    var alias_types = model.alias_types.iterator();
    while (alias_types.next()) |entry| {
        errdefer entry.value_ptr.report();
        const layout = model.layouts.get(entry.key_ptr.*) orelse return invalid(entry.key_ptr.*);
        if (!layout.has_aliases) return error.IncompleteAliasBlock;
    }

    var constants = defs.iterator();
    while (constants.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        // Field and enumeration macros belong in a register header. One here would be lost.
        if (starts(u8, key, "_")) {
            const end = std.mem.indexOfScalarPos(u8, key, 1, '_') orelse key.len;
            if (model.layouts.contains(key[1..end])) return invalid(key);
        }
        if (physical_base(key) or (ends(u8, key, "_BASE") and starts(u8, value, "(") and
            generic_alias(key, try parenthesized(value))))
        {
            const name = try remove_suffix(key, "_BASE");
            if (!binding_names.contains(name)) return invalid(name);
        }
        if (identifier(value) and (std.ascii.isAlphabetic(value[0]) or value[0] == '_') and
            !defs.contains(value)) return invalid(entry.key_ptr.*);
    }

    const count = try number(defs.get("EXT_IRQ_COUNT") orelse return error.MissingInterruptCount);
    if (!irq_done or count == 0) return error.MissingInterruptTable;
    var external: u32 = 0;
    for (interrupts.items) |irq| {
        if (irq.value < 0) continue; // Core exceptions come from the CM33 CPU definition.
        if (irq.value >= count) return invalid(irq.name);
        external += 1;
    }
    if (external != count) return error.IncompleteInterruptTable;

    if (model.layouts.contains("GPIO")) {
        var pins: [4]u32 = undefined;
        for (&pins, "ABCD") |*pin_count, port| {
            const name = try std.fmt.allocPrint(model.arena, "GPIO_P{c}_COUNT", .{port});
            pin_count.* = try number(defs.get(name) orelse return invalid(name));
            if (pin_count.* == 0 or pin_count.* > 16) return invalid(name);
        }
        model.gpio_pins = pins;
    }

    var peripherals: std.ArrayList(Peripheral) = .empty;
    var physical_addresses: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var omitted: Definitions = .empty;
    for (pointers.items) |pointer| {
        errdefer if (pointer.location) |loc| loc.report();
        const binding = try parse_pointer(pointer);
        const type_name = binding.type_name;
        const base_expression = defs.get(binding.base) orelse return invalid(binding.base);
        const base_value = try parenthesized(base_expression);
        const physical = physical_binding(pointer.name) orelse {
            const target = try remove_suffix(base_value, "_BASE");
            const selected = physical_binding(target) orelse return invalid(pointer.name);
            if (!selected.selected or !eq(selected.name, pointer.name) or
                !eq(binding_names.get(target) orelse return invalid(target), type_name)) return invalid(pointer.name);
            continue;
        };
        const address = try number(base_value);
        const address_entry = try physical_addresses.getOrPut(model.arena, address);
        if (address_entry.found_existing) return invalid(pointer.name);
        const name = physical.name;
        if (!physical.selected) {
            if (omitted.contains(name)) return invalid(pointer.name);
            try omitted.put(model.arena, name, type_name);
            continue;
        }
        for (peripherals.items) |peripheral| if (eq(name, peripheral.name)) return invalid(name);
        if (eq(type_name, "EUSART")) {
            try expect_parameter(model.arena, defs, name, "EM2_CAPABLE", @intFromBool(!eq(name, "EUSART1")));
        } else if (eq(type_name, "HFRCO")) {
            try expect_parameter(model.arena, defs, name, "EM23ONDEMAND", @intFromBool(!eq(name, "HFRCO0")));
        } else if (eq(type_name, "TIMER")) {
            const layout = model.layouts.get(type_name) orelse return invalid(type_name);
            const cc = for (layout.members) |member| {
                if (eq(member.name, "CC")) break member.count;
            } else return invalid(type_name);
            try expect_parameter(model.arena, defs, name, "CC_NUM", cc);
            try expect_parameter(model.arena, defs, name, "DTI", 1);
            try expect_parameter(model.arena, defs, name, "DTI_CC_NUM", cc);
        }
        const timer_width = if (eq(type_name, "TIMER")) width: {
            const key = try std.fmt.allocPrint(model.arena, "{s}_CNTWIDTH", .{name});
            const n = try number(defs.get(key) orelse return invalid(key));
            if (n != 16 and n != 32) return invalid(key);
            break :width n;
        } else null;
        try peripherals.append(model.arena, .{
            .name = name,
            .type_name = type_name,
            .base = address,
            .timer_width = timer_width,
        });
    }
    if (peripherals.items.len == 0) return error.MissingPeripherals;

    var omitted_it = omitted.iterator();
    while (omitted_it.next()) |entry| {
        for (peripherals.items) |peripheral| {
            if (eq(peripheral.name, entry.key_ptr.*) and eq(peripheral.type_name, entry.value_ptr.*)) break;
        } else return invalid(entry.key_ptr.*);
    }
    for (interrupts.items) |irq| {
        if (irq.value >= 0 and irq_owner(peripherals.items, irq.name) == null) return invalid(irq.name);
    }

    const license = try license_notice(model.arena, source);
    try writer.print(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<!-- Generated and altered from Silicon Labs Simplicity SDK {s} device headers.
        \\{s}-->
        \\<device schemaVersion="1.3">
        \\  <name>{s}</name>
        \\  <version>{s}</version>
        \\  <description>Silicon Labs {s}</description>
        \\  <cpu>
        \\    <name>CM33</name><revision>r0p4</revision><endian>little</endian>
        \\    <mpuPresent>true</mpuPresent><fpuPresent>true</fpuPresent>
        \\    <nvicPrioBits>4</nvicPrioBits><vendorSystickConfig>false</vendorSystickConfig>
        \\  </cpu>
        \\  <addressUnitBits>8</addressUnitBits><width>32</width><size>32</size>
        \\  <peripherals>
        \\
    , .{ sdk_version, license, part, sdk_version, part });

    var canonical: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (peripherals.items) |peripheral| {
        const type_key = if (peripheral.timer_width == 16) "TIMER_16" else for (geometry.exclusions) |entry| {
            if (eq(peripheral.name, entry.instance)) break peripheral.name;
        } else peripheral.type_name;
        const entry = try canonical.getOrPut(model.arena, type_key);
        if (entry.found_existing) {
            try writer.print("    <peripheral derivedFrom=\"{s}\">\n", .{entry.value_ptr.*});
        } else {
            entry.value_ptr.* = peripheral.name;
            try writer.writeAll("    <peripheral>\n");
        }
        try writer.print("      <name>{s}</name><baseAddress>0x{X}</baseAddress>\n", .{ peripheral.name, peripheral.base });
        for (interrupts.items) |irq| {
            if (irq.value < 0 or !eq(peripheral.name, irq_owner(peripherals.items, irq.name).?)) continue;
            try writer.print("      <interrupt><name>{s}</name><value>{d}</value></interrupt>\n", .{ irq.name, irq.value });
        }
        if (!entry.found_existing) {
            try writer.writeAll("      <registers>\n");
            try model.emit_layout(writer, peripheral.type_name, 8, peripheral.timer_width, peripheral.name);
            try writer.writeAll("      </registers>\n");
        }
        try writer.writeAll("    </peripheral>\n");
    }
    try writer.writeAll("  </peripherals>\n</device>\n");

    for (model.layouts.keys(), model.layouts.values()) |name, layout| {
        if (layout.used) continue;
        // The SE-side mailbox layout has no host-accessible base in the part header.
        if (!eq(name, "SEMAILBOX_APBSE")) return invalid(name);
        var discard: Writer.Discarding = .init(&.{});
        try model.emit_layout(&discard.writer, name, 0, null, "");
    }
    for (model.registers.keys(), model.registers.values()) |key, register| {
        if (!register.used) {
            register.location.report();
            return invalid(key);
        }
    }
    if (defs.contains("PART_NUMBER")) {
        for (geometry.mask_gaps) |entry| {
            if (!model.registers.contains(entry[0])) return invalid(entry[0]);
        }
    }
}

fn irq_owner(peripherals: []const Peripheral, irq: []const u8) ?[]const u8 {
    const owner = for ([_]struct { []const u8, []const u8 }{
        .{ "MPAHBRAM", "DMEM" },         .{ "AES", "RADIOAES" },       .{ "IADC", "IADC0" },
        .{ "SYSRTC_APP", "SYSRTC0" },    .{ "SYSRTC_SEQ", "SYSRTC0" }, .{ "SEMBRX", "SEMAILBOX_HOST" },
        .{ "SEMBTX", "SEMAILBOX_HOST" }, .{ "EMUDG", "EMU" },          .{ "EMUEFP", "EMU" },
    }) |entry| {
        if (eq(irq, entry[0])) break entry[1];
    } else irq;
    for (peripherals) |p| {
        if (eq(owner, p.name) or (starts(u8, owner, p.name) and owner[p.name.len] == '_')) return p.name;
    }
    // CMSIS-SVD needs a peripheral parent for the vectors in RM §3.3.3.
    // These radio, software, debug, and bus vectors have no SDK register binding.
    for ([_][]const u8{
        "AGC",          "BUFC",   "FRC_PRI", "FRC",      "MODEM",    "PROTIMER", "RAC_RSM", "RAC_SEQ", "SYNTH",
        "SW0",          "SW1",    "SW2",     "SW3",      "KERNEL0",  "KERNEL1",  "M33CTI0", "M33CTI1", "FPUEXH",
        "SETAMPERHOST", "RFECA0", "RFECA1",  "AHB2AHB0", "AHB2AHB1",
    }) |exception| {
        if (!eq(irq, exception)) continue;
        for (peripherals) |p| if (eq(p.name, "CMU")) return p.name;
        break;
    }
    return null;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 6) return error.ExpectedInputPartHeaderStubOutputAndSdkVersion;
    const cwd = std.Io.Dir.cwd();
    const preprocessed = try cwd.readFileAlloc(init.io, args[1], arena, .limited(32 * 1024 * 1024));
    const source = try cwd.readFileAlloc(init.io, args[2], arena, .limited(1024 * 1024));
    var lines = try Lines.from_preprocessor(arena, preprocessed, std.fs.path.dirname(args[2]) orelse return error.MissingDeviceDirectory, args[3]);
    var model: Model = .{ .arena = arena };
    var output: Writer.Allocating = .init(arena);
    try read_part(&model, &lines, source, args[5], &output.writer);
    if (eq(args[4], "/dev/stdout")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, output.written());
    } else {
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[4], .data = output.written() });
    }
}

fn parse_fixture(model: *Model, source: []const u8, filename: []const u8) !void {
    var lines = Lines.init(source, filename);
    while (try lines.next()) |line| try model.parse_register_line(line, &lines);
    try model.attach_field_macros();
}

test "C integer bases" {
    try std.testing.expectEqual(@as(u32, 8), try number("010UL"));
    try std.testing.expectEqual(@as(u32, 10), try number("10UL"));
    try std.testing.expectEqual(@as(u32, 16), try number("0x10UL"));
    try std.testing.expectError(error.UnsupportedHeader, number("08UL"));
    try std.testing.expectError(error.UnsupportedHeader, number("0b10"));
}

const fixture =
    \\#define FIXTURE_H
    \\#define DEMO_HAS_SET_CLEAR
    \\typedef struct lane_typedef {
    \\  __IM uint32_t STATUS[1U];
    \\  uint32_t RESERVED0[3U];
    \\} DEMO_LANE_TypeDef;
    \\typedef struct demo_typedef {
    \\  __IOM uint32_t CTRL;
    \\  DEMO_LANE_TypeDef LANE[2U];
    \\  uint32_t RESERVED0[1015U];
    \\  __IOM uint32_t CTRL_SET;
    \\  DEMO_LANE_TypeDef LANE_SET[2U];
    \\  uint32_t RESERVED1[1015U];
    \\  __IOM uint32_t CTRL_CLR;
    \\  DEMO_LANE_TypeDef LANE_CLR[2U];
    \\  uint32_t RESERVED2[1015U];
    \\  __IOM uint32_t CTRL_TGL;
    \\  DEMO_LANE_TypeDef LANE_TGL[2U];
    \\} DEMO_TypeDef;
    \\#define _DEMO_CTRL_RESETVALUE 0x4UL
    \\#define _DEMO_CTRL_MASK 0xCUL
    \\#define _DEMO_CTRL_MODE_SHIFT 2
    \\#define _DEMO_CTRL_MODE_MASK 0xCUL
    \\#define _DEMO_CTRL_MODE_DEFAULT 1UL
    \\#define DEMO_CTRL_MODE_DEFAULT (_DEMO_CTRL_MODE_DEFAULT << 2)
    \\#define _DEMO_CTRL_MODE_RUN 1UL
    \\#define DEMO_CTRL_MODE_RUN (_DEMO_CTRL_MODE_RUN << 2)
    \\#define _DEMO_LANE_STATUS_RESETVALUE 0x0UL
    \\#define _DEMO_LANE_STATUS_MASK 0x0UL
;

test "header layout, nested and singleton arrays, modes and verified aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var model: Model = .{ .arena = arena.allocator() };
    try parse_fixture(&model, fixture, "fixture.h");
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try model.emit_layout(&out.writer, "DEMO", 0, null, "");
    const actual = out.written();
    for ([_][]const u8{
        "<dim>2</dim><dimIncrement>0x10</dimIncrement>",
        "<name>LANE[%s]</name><addressOffset>0x4</addressOffset>",
        "<dim>1</dim><dimIncrement>0x4</dimIncrement>",
        "<name>STATUS[%s]</name>",
        "<access>read-only</access>",
        "<name>MODE</name><bitOffset>2</bitOffset><bitWidth>2</bitWidth>",
        "<enumeratedValue><name>RUN</name><value>0x1</value></enumeratedValue>",
        "<enumeratedValue><name>DEFAULT</name><value>0x1</value></enumeratedValue>",
    }) |expected| {
        try std.testing.expect(std.mem.indexOf(u8, actual, expected) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, actual, "_SET") == null);
}

test "reject unsupported declarations and an alias with different stride or access" {
    const cases = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "__IM uint32_t STATUS", .to = "__IM uint16_t STATUS" },
        .{ .from = "CTRL_SET;", .to = "CTRL_OTHER;" },
        .{ .from = "LANE_CLR[2U]", .to = "LANE_CLR[1U]" },
        .{ .from = "__IOM uint32_t CTRL_TGL", .to = "__IM uint32_t CTRL_TGL" },
        .{ .from = "RESERVED0[1015U]", .to = "RESERVED0[1016U]" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var model: Model = .{ .arena = arena.allocator() };
        const source = try std.mem.replaceOwned(u8, model.arena, fixture, case.from, case.to);
        try std.testing.expectError(error.UnsupportedHeader, parse_fixture(&model, source, "fixture.h"));
    }
}

test "reject unsupported enum expressions, unknown macros and malformed masks" {
    const cases = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "_MODE_RUN 1UL", .to = "_MODE_RUN (1UL | 2UL)" },
        .{ .from = "_MODE_RUN 1UL", .to = "_MODE_RUN 4UL" },
        .{ .from = "_MODE_RUN 1UL", .to = "_OTHER_RUN 1UL" },
        .{ .from = "_MODE_MASK 0xCUL", .to = "_MODE_MASK 0x8UL" },
        .{ .from = "<< 2)", .to = "<< 3)" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var model: Model = .{ .arena = arena.allocator() };
        const source = try std.mem.replaceOwned(u8, model.arena, fixture, case.from, case.to);
        try parse_fixture(&model, source, "fixture.h");
        var out: Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try std.testing.expectError(error.UnsupportedHeader, model.emit_layout(&out.writer, "DEMO", 0, null, ""));
    }
}

test "reject deleted field macros when the register mask remains" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var model: Model = .{ .arena = arena.allocator() };
    const start = std.mem.indexOf(u8, fixture, "#define _DEMO_CTRL_MODE_SHIFT").?;
    const end = std.mem.indexOf(u8, fixture, "#define _DEMO_LANE_STATUS_RESETVALUE").?;
    const no_fields = try std.mem.concat(model.arena, u8, &.{ fixture[0..start], fixture[end..] });
    try parse_fixture(&model, no_fields, "fixture.h");
    var output: Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try std.testing.expectError(error.UnsupportedHeader, model.emit_layout(&output.writer, "DEMO", 0, null, ""));
}

test "EUSART1 omits EM2-only registers and fields from the shared SDK layout" {
    const header =
        \\#define EUSART_H
        \\typedef struct eusart_typedef {
        \\  __IOM uint32_t CFG1;
        \\  __IOM uint32_t IRLFCFG;
        \\  __IOM uint32_t IF;
        \\  __IOM uint32_t IEN;
        \\} EUSART_TypeDef;
        \\#define _EUSART_CFG1_RESETVALUE 0
        \\#define _EUSART_CFG1_MASK 7
        \\#define _EUSART_CFG1_KEEP_SHIFT 0
        \\#define _EUSART_CFG1_KEEP_MASK 1
        \\#define _EUSART_CFG1_TXDMAWU_SHIFT 1
        \\#define _EUSART_CFG1_TXDMAWU_MASK 2
        \\#define _EUSART_CFG1_RXDMAWU_SHIFT 2
        \\#define _EUSART_CFG1_RXDMAWU_MASK 4
        \\#define _EUSART_IRLFCFG_RESETVALUE 0
        \\#define _EUSART_IRLFCFG_MASK 1
        \\#define _EUSART_IRLFCFG_IRLFEN_SHIFT 0
        \\#define _EUSART_IRLFCFG_IRLFEN_MASK 1
        \\#define _EUSART_IF_RESETVALUE 0
        \\#define _EUSART_IF_MASK 1
        \\#define _EUSART_IF_CSWU_SHIFT 0
        \\#define _EUSART_IF_CSWU_MASK 1
        \\#define _EUSART_IEN_RESETVALUE 0
        \\#define _EUSART_IEN_MASK 1
        \\#define _EUSART_IEN_CSWU_SHIFT 0
        \\#define _EUSART_IEN_CSWU_MASK 1
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var model: Model = .{ .arena = arena.allocator() };
    try parse_fixture(&model, header, "eusart.h");
    var lf: Writer.Allocating = .init(std.testing.allocator);
    defer lf.deinit();
    var hf: Writer.Allocating = .init(std.testing.allocator);
    defer hf.deinit();
    try model.emit_layout(&lf.writer, "EUSART", 0, null, "EUSART0");
    try model.emit_layout(&hf.writer, "EUSART", 0, null, "EUSART1");
    for ([_][]const u8{ "IRLFCFG", "TXDMAWU", "RXDMAWU", "CSWU" }) |name| {
        try std.testing.expect(std.mem.indexOf(u8, lf.written(), name) != null);
        try std.testing.expect(std.mem.indexOf(u8, hf.written(), name) == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, hf.written(), "<name>KEEP</name>") != null);
    try std.testing.expect(std.mem.indexOf(u8, hf.written(), "<name>IF</name><addressOffset>0x8") != null);
}

test "device paths use components and only the supplied core stub is exempt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\# 1 "<built-in>"
        \\#define BUILTIN 1
        \\# 1 "/sdk/stub/core_cm33.h"
        \\#define STUB 1
        \\# 10 "/sdk/Include/sub/other/modes.h"
        \\#define _DEMO_CTRL_VAL_NESTED 2UL
        \\# 20 "/sdk/Include/sub/../../Include-other/core_cm33.h"
        \\#define _DEMO_CTRL_VAL_EXTERNAL 3UL
    ;
    var lines = try Lines.from_preprocessor(arena.allocator(), source, "/sdk/Include", "/sdk/stub/core_cm33.h");
    try std.testing.expectEqualStrings("#define _DEMO_CTRL_VAL_NESTED 2UL", (try lines.next()).?);
    try std.testing.expectError(error.UnsupportedHeader, lines.next());
    try std.testing.expectEqual(@as(usize, 20), lines.location.line);
}
