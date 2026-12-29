//! Checks in the assembly of test/programs/critical_section.zig that the compiler moved no load across
//! an instruction that enables interrupts or orders memory accesses.
//! usage: check_critical_section <assembly file>...
const std = @import("std");

const Function = struct { name: []const u8, start: ?[]const u8 = null, end: []const u8 };

const Family = struct {
    loads: []const []const u8,
    functions: []const Function,
};

const cortex_m = [_]Function{
    .{ .name = "masked_loads", .start = "cpsid", .end = "cpsie" },
    .{ .name = "loads_before_dsb", .end = "dsb" },
    .{ .name = "loads_before_dmb", .end = "dmb" },
    .{ .name = "loads_before_isb", .end = "isb" },
};

const families = std.StaticStringMap(Family).initComptime(.{
    .{ "riscv32-generic_rv32", Family{ .loads = &.{ "lw", "c.lw" }, .functions = &.{
        .{ .name = "masked_loads", .start = "csrci", .end = "csrsi" },
        .{ .name = "loads_before_fence", .end = "fence" },
        .{ .name = "loads_before_csrs", .end = "csrs" },
        .{ .name = "loads_before_csrc", .end = "csrc" },
        .{ .name = "loads_before_csrw", .end = "csrw" },
        .{ .name = "loads_before_csrrs", .end = "csrrs" },
        .{ .name = "loads_before_csrrc", .end = "csrrc" },
    } } },
    .{ "avr-avr5", Family{ .loads = &.{ "lds", "ld", "ldd" }, .functions = &.{
        .{ .name = "masked_loads", .start = "cli", .end = "sei" },
    } } },
    .{ "msp430-msp430", Family{ .loads = &.{"mov"}, .functions = &.{
        .{ .name = "masked_loads", .start = "dint", .end = "eint" },
    } } },
    .{ "thumb-cortex_m0plus", Family{ .loads = &.{ "ldr", "ldm" }, .functions = &cortex_m } },
    .{ "thumb-cortex_m4", Family{ .loads = &.{ "ldr", "ldrd", "ldm" }, .functions = &cortex_m ++ .{
        Function{ .name = "loads_before_disable_fault_irq", .end = "cpsid" },
        Function{ .name = "loads_before_enable_fault_irq", .end = "cpsie" },
    } } },
});

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 2) return error.MissingAssembly;
    var failed = false;
    for (args[1..]) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(init.io, path, gpa, .limited(1024 * 1024));
        const base = std.fs.path.basename(path);
        const family = families.get(std.fs.path.stem(path)) orelse return error.UnknownFamily;
        for (family.functions) |function| {
            check(text, family.loads, function) catch |err| {
                std.log.err("{s}: {s}: {}", .{ base, function.name, err });
                failed = true;
            };
        }
    }
    if (failed) return error.CheckFailed;
}

fn check(text: []const u8, loads: []const []const u8, function: Function) !void {
    const label = find_label(text, function.name) orelse return error.MissingFunction;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, label) and std.mem.startsWith(u8, line[label.len..], ":")) break;
    } else return error.MissingFunction;

    var phase: enum { before, inside, after } = if (function.start == null) .inside else .before;
    var inside: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, ".Lfunc_end")) break;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const mnemonic = words.next() orelse continue;
        if (phase == .before and std.mem.eql(u8, mnemonic, function.start.?)) {
            phase = .inside;
        } else if (phase == .inside and std.mem.eql(u8, mnemonic, function.end)) {
            phase = .after;
        } else if (reads_variable(loads, mnemonic, words.rest())) switch (phase) {
            .inside => inside += 1,
            .before, .after => return error.LoadOutsideSection,
        };
    } else return error.MissingFunctionEnd;
    if (phase != .after) return error.MissingInstruction;
    if (inside == 0) return error.MissingLoad;
}

fn reads_variable(loads: []const []const u8, mnemonic: []const u8, operands: []const u8) bool {
    // Thumb code marks the 32-bit form of an instruction with `.w`.
    const name = std.mem.cutSuffix(u8, mnemonic, ".w") orelse mnemonic;
    for (loads) |load| {
        if (std.mem.eql(u8, name, load)) break;
    } else return false;
    // An MSP430 `mov` loads if its first operand is an address.
    if (std.mem.eql(u8, name, "mov")) return std.mem.startsWith(u8, operands, "&");
    // Thumb code loads constants from beside the function.
    return std.mem.find(u8, operands, ".LCPI") == null;
}

/// An export is an alias: `name = label`.
fn find_label(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const alias = std.mem.cutPrefix(u8, line, name) orelse continue;
        const label = std.mem.cutPrefix(u8, alias, " = ") orelse continue;
        // AVR names the address of a function `pm(label)`.
        if (std.mem.cutPrefix(u8, label, "pm(")) |inner| return std.mem.trimEnd(u8, inner, ")");
        return label;
    }
    return null;
}
