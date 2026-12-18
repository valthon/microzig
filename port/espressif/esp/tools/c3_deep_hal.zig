//! Derive the C3 deep-sleep HAL while preserving stock ELF symbol numbering.
const std = @import("std");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 5) return error.ExpectedHalRootSourcesLinkerAndOutput;
    const io = init.io;
    const gpa = init.gpa;
    const cwd = Dir.cwd();
    const sources = try cwd.openDir(io, args[2], .{ .iterate = true });
    defer sources.close(io);
    try cwd.createDirPath(io, args[4]);
    const output = try cwd.openDir(io, args[4], .{});
    defer output.close(io);
    // A step re-run after an interrupted build finds its old output here.
    try output.deleteTree(io, "hal");
    try output.createDirPath(io, "hal");
    const hal = try output.openDir(io, "hal", .{});
    defer hal.close(io);

    var walker = try sources.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => try hal.createDir(io, entry.path, .default_dir),
            .file => try entry.dir.copyFile(entry.basename, hal, entry.path, io, .{ .replace = true }),
            else => return error.UnexpectedHalSourceEntry,
        }
    }

    const root = try cwd.readFileAlloc(io, args[1], gpa, .unlimited);
    defer gpa.free(root);
    const derived_root = try replace(gpa, args[1], root, "    cache.init();", "    sleep.startup();\n    cache.init();");
    defer gpa.free(derived_root);
    try output.writeFile(io, .{ .sub_path = "hal.zig", .data = derived_root });

    const clocks = try sources.readFileAlloc(io, "clocks.zig", gpa, .unlimited);
    defer gpa.free(clocks);
    const derived_clocks = try replace(gpa, "clocks.zig", clocks,
        \\.esp32_c3 => @import("sleep.zig"),
    ,
        \\.esp32_c3 => @import("sleep_c3_api.zig"),
    );
    defer gpa.free(derived_clocks);
    try hal.writeFile(io, .{ .sub_path = "clocks.zig", .data = derived_clocks });

    // The stock light-sleep routine writes directly to the opted-in diagnostics.
    const sleep = try sources.readFileAlloc(io, "sleep.zig", gpa, .unlimited);
    defer gpa.free(sleep);
    const diagnostics = "pub const Diagnostics = struct {";
    const start = std.mem.find(u8, sleep, diagnostics) orelse return missing_hook("sleep.zig");
    const end = std.mem.findPos(u8, sleep, start, "\n\npub const Error") orelse return missing_hook("sleep.zig");
    const derived_sleep = try replace(gpa, "sleep.zig", sleep, sleep[start..end],
        \\pub const Diagnostics = @import("sleep_c3_api.zig").Diagnostics;
    );
    defer gpa.free(derived_sleep);
    try hal.writeFile(io, .{ .sub_path = "sleep.zig", .data = derived_sleep });

    // Keep the RAM tail identifiable and reserve its shared SRAM in DRAM.
    const linker = try cwd.readFileAlloc(io, args[3], gpa, .unlimited);
    defer gpa.free(linker);
    const tail = try replace(gpa, args[3], linker, "  .ram_data_dummy (NOLOAD)",
        \\  .ram.text.c3_sleep : ALIGN(16) {
        \\    *(.c3_sleep_iram)
        \\  } > IRAM
        \\
        \\  .ram_data_dummy (NOLOAD)
    );
    defer gpa.free(tail);
    const derived_linker = try replace(gpa, args[3], tail, "    . = ALIGN(ALIGNOF(.ram.text.wifi)) + SIZEOF(.ram.text.wifi);",
        \\    . = ALIGN(ALIGNOF(.ram.text.wifi)) + SIZEOF(.ram.text.wifi);
        \\    . = ALIGN(ALIGNOF(.ram.text.c3_sleep)) + SIZEOF(.ram.text.c3_sleep);
    );
    defer gpa.free(derived_linker);
    try output.writeFile(io, .{ .sub_path = "image_boot_sections.ld", .data = derived_linker });
}

fn replace(gpa: Allocator, path: []const u8, source: []const u8, old: []const u8, new: []const u8) ![]u8 {
    const start = std.mem.find(u8, source, old) orelse return missing_hook(path);
    const end = start + old.len;
    if (std.mem.findPos(u8, source, end, old) != null) return missing_hook(path);
    return std.mem.concat(gpa, u8, &.{ source[0..start], new, source[end..] });
}

fn missing_hook(path: []const u8) error{InvalidOverlayInput} {
    std.log.err("expected one C3 deep-sleep hook in {s}", .{path});
    return error.InvalidOverlayInput;
}
