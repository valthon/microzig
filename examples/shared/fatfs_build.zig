const std = @import("std");
pub fn add_fatfs(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    exfat: bool,
    libc_name: []const u8,
) *std.Build.Module {
    const config = b.addConfigHeader(.{ .style = .blank, .include_path = "ffconf.h" }, .{
        .FFCONF_DEF = 80386,
        .FF_FS_READONLY = 0,
        .FF_FS_RPATH = 0,
        .FF_MULTI_PARTITION = 0,
        .FF_LFN_UNICODE = 0,
        .FF_USE_LABEL = 0,
        .FF_CODE_PAGE = 437,
        .FF_VOLUMES = 1,
        .FF_MIN_SS = 512,
        .FF_MAX_SS = 512,
        .FF_FS_TINY = 1,
        .FF_FS_NORTC = 1,
        .FF_NORTC_MON = 1,
        .FF_NORTC_MDAY = 1,
        .FF_NORTC_YEAR = 2025,
        // Use the stack for long-name work areas. exFAT requires LFN and uses
        // the wider LBA type for GPT and the full SDXC sector count.
        .FF_USE_LFN = @as(u8, if (exfat) 2 else 0),
        .FF_MAX_LFN = 255,
        .FF_LFN_BUF = 255,
        .FF_SFN_BUF = 12,
        .FF_FS_EXFAT = exfat,
        .FF_LBA64 = exfat,
        .FF_MIN_GPT = 0x10000000,
    });
    const source = dep.path("source");
    const bindings = b.addTranslateC(.{
        .root_source_file = source.path(b, "diskio.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    bindings.addConfigHeader(config);
    const mod = bindings.createModule();
    mod.addConfigHeader(config);
    mod.addCSourceFile(.{ .file = source.path(b, "ff.c"), .flags = &.{"-std=c99"} });
    if (exfat) mod.addCSourceFile(.{ .file = source.path(b, "ffunicode.c"), .flags = &.{"-std=c99"} });
    const libc = b.dependency(libc_name, .{
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    });
    mod.linkLibrary(libc.artifact("foundation"));
    return mod;
}
