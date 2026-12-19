const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const flags = @import("flags");
const esp_image = @import("esp_image");

const ChipId = esp_image.ChipId;
const FlashFreq = esp_image.FlashFreq;
const FlashMode = esp_image.FlashMode;
const FlashSize = esp_image.FlashSize;
const Flash_MMU_PageSize = esp_image.Flash_MMU_PageSize;

pub const std_options: std.Options = .{
    .log_level = .warn,
};

var elf_file_reader_buf: [1024]u8 = undefined;
var elf_file_hashing_buf: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
var output_writer_buf: [1024]u8 = undefined;

const CLI_Args = struct {
    help: bool = false,
    output: ?[]const u8 = null,
    chip_id: ?ChipId = null,
    min_rev: ?u16 = null,
    max_rev: ?u16 = null,
    no_digest: bool = false,
    flash_freq: ?FlashFreq = null,
    flash_mode: ?FlashMode = null,
    flash_size: ?FlashSize = null,
    app_partition_size: ?u32 = null,
    flash_mmu_page_size: ?Flash_MMU_PageSize = null,
    segments: bool = false,
    ram_only: bool = false,

    pub const default: CLI_Args = .{};

    pub const usage =
        \\--help                                     Show this message
        \\--output=<str>                             Path to save the generated file
        \\--chip_id=<ChipId>                         Chip id
        \\--min_rev=<u16>                            Minimal chip revision (in format: major * 100 + minor)
        \\--max_rev=<u16>                            Maximal chip revision (in format: major * 100 + minor)
        \\--no_digest                                Don't append a SHA256 digest of the entire image after the checksum
        \\--flash_freq=<FlashFreq>                   SPI Flash frequency (H2: 16m, 32m, 64m)
        \\--flash_mode=<FlashMode>                   SPI Flash mode
        \\--flash_size=<FlashSize>                   SPI Flash size in megabytes
        \\--app_partition_size=<u32>                 Maximum packaged app size in bytes
        \\--flash_mmu-page_size=<FlashMMU_PageSize>  Flash MMU page size
        \\--segments                                 Use program headers instead of section headers
        \\--ram_only                                 ROM-loader image; reject any flash mappings
        \\ESP32-P4 requires --min_rev=0 --max_rev=199 or --min_rev=300 --max_rev=399.
        \\<str>
        \\
    ;
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cli_args, const positionals = try flags.parse(CLI_Args, init.arena.allocator(), args);

    var stdout = std.Io.File.stderr().writer(io, &.{});
    if (cli_args.help) {
        try stdout.interface.print("{s}", .{CLI_Args.usage});
        return;
    }

    const elf_path = if (positionals.len > 0) positionals[0] else return error.MissingInputFile;
    const output_path = cli_args.output orelse return error.MissingOutputFile;
    convert(io, gpa, .cwd(), cli_args, elf_path, output_path) catch |err| {
        if (err == error.InvalidFlashSegmentLayout) {
            try stdout.interface.writeAll(if (cli_args.ram_only)
                "ROM-loader --ram_only images must not contain flash-mapped segments.\n"
            else
                "IDF bootloader requires exactly two flash-mapped segments on shared D/I chips, or at most one DROM and one IROM segment on separate-window chips. Keep appdesc and rodata contiguous in the linker script.\n");
        }
        return err;
    };
}

fn convert(io: std.Io, gpa: std.mem.Allocator, dir: std.Io.Dir, cli_args: CLI_Args, elf_path: []const u8, output_path: []const u8) !void {
    const chip_id = cli_args.chip_id orelse return error.MissingChipId;
    const chip = chips.get(chip_id) orelse {
        std.log.err("support for chip `{s}` is not implemented yet", .{@tagName(chip_id)});
        return error.UnimplementedChip;
    };

    const revisions = try image_revisions(chip_id, cli_args);

    const flash_freq = cli_args.flash_freq orelse return error.MissingFlashFreq;
    const flash_speed_code = flash_freq.header_code(chip_id) orelse {
        std.log.err("flash frequency `{t}` is not supported by chip `{t}`", .{ flash_freq, chip_id });
        return error.UnsupportedFlashFrequency;
    };
    const flash_mode = cli_args.flash_mode orelse return error.MissingFlashMode;
    const flash_size = cli_args.flash_size orelse return error.MissingFlashSize;
    var flash_mmu_page_size: Flash_MMU_PageSize = esp_image.DEFAULT_FLASH_MMU_PAGE_SIZE;
    if (cli_args.flash_mmu_page_size) |page_size_override| {
        if (chip.supported_flash_mmu_page_sizes) |supported_flash_mmu_page_sizes| {
            if (std.mem.findScalar(Flash_MMU_PageSize, supported_flash_mmu_page_sizes, page_size_override) != null) {
                flash_mmu_page_size = page_size_override;
            } else {
                std.log.err("flash mmu page size `{t}` is not supported by chip `{t}`... using default `{t}`", .{
                    flash_mmu_page_size,
                    chip_id,
                    esp_image.DEFAULT_FLASH_MMU_PAGE_SIZE,
                });
            }
        }
    }

    const elf_file = try dir.openFile(io, elf_path, .{});
    defer elf_file.close(io);

    var elf_file_reader = elf_file.reader(io, &elf_file_reader_buf);
    var elf_file_hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    {
        var hashing: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&elf_file_hashing_buf);
        _ = try elf_file_reader.interface.streamRemaining(&hashing.writer);
        try hashing.writer.flush();
        hashing.hasher.final(&elf_file_hash);
        try elf_file_reader.seekTo(0);
    }

    const elf_header = try std.elf.Header.read(&elf_file_reader.interface);

    const entry_point: u32 = @intCast(elf_header.entry);

    var flash_segments: std.ArrayList(Segment) = .empty;
    defer flash_segments.deinit(gpa);
    defer for (flash_segments.items) |segment| {
        segment.deinit(gpa);
    };

    var ram_segments: std.ArrayList(Segment) = .empty;
    defer ram_segments.deinit(gpa);
    defer for (ram_segments.items) |segment| {
        segment.deinit(gpa);
    };

    {
        var info_list: std.ArrayList(SegmentInfo) = .empty;
        defer info_list.deinit(gpa);

        if (cli_args.segments) {
            var it = elf_header.iterateProgramHeaders(&elf_file_reader);
            while (try it.next()) |hdr| {
                if (hdr.type == std.elf.PT.LOAD and hdr.memsz > 0 and hdr.filesz > 0) {
                    try info_list.append(gpa, .{
                        .addr = @as(u32, @intCast(hdr.paddr)),
                        .file_offset = @as(u32, @intCast(hdr.offset)),
                        .size = @as(u32, @intCast(hdr.filesz)),
                    });
                }
            }
        } else {
            var it = elf_header.iterateSectionHeaders(&elf_file_reader);
            while (try it.next()) |hdr| {
                if (hdr.sh_type == @backingInt(std.elf.SHT.PROGBITS) and hdr.sh_flags & std.elf.SHF_ALLOC != 0 and hdr.sh_size > 0) {
                    try info_list.append(gpa, .{
                        .addr = @as(u32, @intCast(hdr.sh_addr)),
                        .file_offset = @as(u32, @intCast(hdr.sh_offset)),
                        .size = @as(u32, @intCast(hdr.sh_size)),
                    });
                }
            }
        }

        if (info_list.items.len == 0) {
            std.log.err("no segments found in elf", .{});
            return error.NoSegments;
        }
        std.sort.insertion(SegmentInfo, info_list.items, {}, SegmentInfo.less_than);

        for (info_list.items) |info| {
            var segment_info = info;
            if (chip_id == .esp32_p4 and cli_args.segments and info.addr == p4_flash_base) {
                // LLD includes the linker script's NOLOAD prefix in this
                // PT_LOAD. The app descriptor must begin at image byte 32.
                if (info.size <= p4_app_offset) return error.MissingAppDescriptor;
                try elf_file_reader.seekTo(info.file_offset);
                const prefix = try elf_file_reader.interface.takeArray(p4_app_offset);
                if (!std.mem.allEqual(u8, prefix, 0)) return error.InvalidAppDescriptorPrefix;
                segment_info.addr += p4_app_offset;
                segment_info.file_offset += p4_app_offset;
                segment_info.size -= p4_app_offset;
            }

            if ((chip.irom_map_start <= segment_info.addr and segment_info.addr < chip.irom_map_end) or
                (chip.drom_map_start <= segment_info.addr and segment_info.addr < chip.drom_map_end))
            {
                try flash_segments.append(gpa, try .init(gpa, segment_info, &elf_file_reader));
            } else {
                try ram_segments.append(gpa, try .init(gpa, segment_info, &elf_file_reader));
            }
        }
    }

    // TODO: move app desc to the start of the image. This is currently done
    // accidentally on esp32c3 because of the memory map (DROM comes before
    // IROM).

    // merge segments, then pad each to a multiple of 4
    try do_segment_merge(gpa, &flash_segments);
    try do_segment_merge(gpa, &ram_segments);
    try check_flash_segments(chip, flash_segments.items, cli_args.ram_only);

    for (flash_segments.items) |segment| {
        std.log.debug("flash segment at addr 0x{x} of size 0x{x}", .{ segment.addr, segment.size });
    }

    for (ram_segments.items) |segment| {
        std.log.debug("ram segment at addr 0x{x} of size 0x{x}", .{ segment.addr, segment.size });
    }

    if (chip_id == .esp32_p4 and (flash_segments.items.len == 0 or
        flash_segments.items[0].addr != p4_flash_base + p4_app_offset))
        return error.MissingAppDescriptor;

    if (flash_segments.items.len > 0) {
        var reader: std.Io.Reader = .fixed(flash_segments.items[0].data);
        var app_desc: esp_image.AppDesc = try reader.takeStruct(esp_image.AppDesc, .little);

        if (app_desc.magic == esp_image.AppDesc.MAGIC) {
            std.log.debug("detected app_desc... we shall modify it", .{});

            var writer: std.Io.Writer = .fixed(flash_segments.items[0].data);
            // TODO: override time and date
            set_efuse_block_limits(&app_desc, chip_id, cli_args);
            app_desc.mmu_page_size = flash_mmu_page_size;
            app_desc.app_elf_sha256 = elf_file_hash;
            try writer.writeStruct(app_desc, .little);
        } else if (chip_id == .esp32_p4) return error.MissingAppDescriptor;
    }

    var segment_data: std.Io.Writer.Allocating = .init(gpa);
    defer segment_data.deinit();

    var segment_count: usize = 0;
    var checksum: u8 = esp_image.CHECKSUM_XOR_BYTE;
    {
        for (flash_segments.items) |*segment| {
            while (segment.get_flash_align_padding_len(segment_data.writer.end + esp_image.IMAGE_HEADER_LEN, flash_mmu_page_size)) |pad_len| {
                if (ram_segments.items.len > 0 and pad_len > esp_image.SEGMENT_HEADER_LEN) {
                    const ram_seg = &ram_segments.items[ram_segments.items.len - 1];
                    try ram_seg.write_to(gpa, &segment_data.writer, pad_len, &checksum);
                    if (ram_seg.size == 0) {
                        ram_segments.items.len -= 1;
                    }
                } else {
                    var padding_seg: Segment = try .init_padding(gpa, pad_len);
                    defer padding_seg.deinit(gpa);
                    try padding_seg.write_to(gpa, &segment_data.writer, null, &checksum);
                }
                segment_count += 1;
            }

            try segment.write_to(gpa, &segment_data.writer, null, &checksum);
            segment_count += 1;
        }

        for (ram_segments.items) |*segment| {
            try segment.write_to(gpa, &segment_data.writer, null, &checksum);
            segment_count += 1;
        }
    }

    // IDF esp_image_format.h / verify_image_header: padding also counts.
    if (segment_count > 16) return error.TooManyImageSegments;

    if (cli_args.app_partition_size) |capacity| {
        const body_size = esp_image.IMAGE_HEADER_LEN + segment_data.written().len;
        const size = image_size(body_size, !cli_args.no_digest);
        check_partition_size(size, capacity) catch |err| {
            std.log.err("ESP app image is {d} bytes, exceeding its {d}-byte partition by {d} bytes", .{
                size, capacity, size - capacity,
            });
            return err;
        };
    }

    const output_file = try dir.createFile(io, output_path, .{});
    defer output_file.close(io);
    var output_file_writer = output_file.writer(io, &.{});

    var sha256_hasher = output_file_writer.interface.hashed(Sha256.init(.{}), &output_writer_buf);

    const file_header: FileHeader = .{
        .number_of_segments = @intCast(segment_count),
        .flash_mode = flash_mode,
        .flash_size = flash_size,
        .flash_speed_code = flash_speed_code,
        .entry_point = entry_point,
    };

    const extended_file_header: ExtendedFileHeader = .{
        .wp = .disabled,
        .flash_pins_drive_settings = 0, // TODO: figure out what to set this to
        .chip_id = chip_id,
        .min_rev = revisions.min,
        .max_rev = revisions.max,
        .hash = !cli_args.no_digest,
    };

    try file_header.write_to(&sha256_hasher.writer);
    try extended_file_header.write_to(&sha256_hasher.writer);

    try sha256_hasher.writer.writeAll(segment_data.written());

    // TODO: Add secure boot option (v1 or v2) and append a signature if enabled.

    try sha256_hasher.writer.flush(); // flush before getting the position
    try sha256_hasher.writer.splatByteAll(0, 15 - output_file_writer.pos % 16);
    try sha256_hasher.writer.writeByte(checksum);

    try sha256_hasher.writer.flush();

    if (!cli_args.no_digest) {
        try output_file_writer.interface.writeAll(&sha256_hasher.hasher.finalResult());
        try output_file_writer.interface.flush();
    }
}

fn image_size(body_size: usize, digest: bool) usize {
    const through_checksum = std.mem.alignForward(usize, body_size + 1, 16);
    return through_checksum + if (digest) @as(usize, Sha256.digest_length) else 0;
}

fn check_partition_size(size: usize, capacity: u32) error{AppPartitionOverflow}!void {
    if (size > capacity) return error.AppPartitionOverflow;
}

/// IDF v5.4, v5.5.1 and v6.1.1 bootloader_utility.c: unpack_load_app.
/// Shared D/I windows use a two-element mapping array and assert exactly two;
/// separate windows retain only the last segment in each window.
fn check_flash_segments(chip: Chip, segments: []const Segment, ram_only: bool) error{InvalidFlashSegmentLayout}!void {
    if (ram_only) {
        if (segments.len != 0) return error.InvalidFlashSegmentLayout;
        return;
    }
    if (chip.irom_map_start == chip.drom_map_start) {
        if (segments.len != 2) return error.InvalidFlashSegmentLayout;
    } else {
        var irom: usize = 0;
        var drom: usize = 0;
        for (segments) |segment| {
            if (segment.addr >= chip.irom_map_start and segment.addr < chip.irom_map_end) irom += 1;
            if (segment.addr >= chip.drom_map_start and segment.addr < chip.drom_map_end) drom += 1;
        }
        if (irom > 1 or drom > 1) return error.InvalidFlashSegmentLayout;
    }
}

test "IDF mapping slots apply per window, including missing shared mappings" {
    const gpa = std.testing.allocator;
    var a = try test_segment(gpa, 0x42000020, "abcd");
    defer a.deinit(gpa);
    var b = try test_segment(gpa, 0x42010020, "efgh");
    defer b.deinit(gpa);
    var d = try test_segment(gpa, 0x3c000020, "ijkl");
    defer d.deinit(gpa);
    for ([_]ChipId{ .esp32_c6, .esp32_h2 }) |id| {
        try check_flash_segments(chips.get(id).?, &.{ a, b }, false);
        try std.testing.expectError(error.InvalidFlashSegmentLayout, check_flash_segments(chips.get(id).?, &.{a}, false));
        try std.testing.expectError(error.InvalidFlashSegmentLayout, check_flash_segments(chips.get(id).?, &.{}, false));
        try std.testing.expectError(error.InvalidFlashSegmentLayout, check_flash_segments(chips.get(id).?, &.{ a, b, a }, false));
        try check_flash_segments(chips.get(id).?, &.{}, true);
        try std.testing.expectError(error.InvalidFlashSegmentLayout, check_flash_segments(chips.get(id).?, &.{ a, b }, true));
    }
    try check_flash_segments(chips.get(.esp32_c3).?, &.{ d, a }, false);
    try std.testing.expectError(error.InvalidFlashSegmentLayout, check_flash_segments(chips.get(.esp32_c3).?, &.{ a, b }, false));
    try std.testing.expectError(error.InvalidFlashSegmentLayout, check_flash_segments(chips.get(.esp32_c3).?, &.{ d, d }, false));
}

test "app descriptor hashes the whole ELF including an incomplete writer buffer" {
    try check_program_header_app(.esp32_c6, 0x42000000 + p4_app_offset, 0, null);
}

test "P4 program-header conversion preserves the first mapped application descriptor" {
    try check_program_header_app(.esp32_p4, p4_flash_base, p4_app_offset, 0);
    try check_program_header_app(.esp32_p4, p4_flash_base, p4_app_offset, 300);
}

fn check_program_header_app(chip: ChipId, address: u32, prefix: usize, min_rev: ?u16) !void {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const app_offset = esp_image.IMAGE_HEADER_LEN + esp_image.SEGMENT_HEADER_LEN;
    const Ehdr = std.elf.Elf32.Ehdr;
    const Phdr = std.elf.Elf32.Phdr;
    // Leave a partial write after filling both buffers on the first read.
    var elf: [elf_file_reader_buf.len + elf_file_hashing_buf.len + 24]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&elf);
    try writer.writeStruct(Ehdr{
        .ident = .{ .class = .@"32", .data = .@"2LSB", .version = 1, .osabi = .NONE, .abiversion = 0 },
        .type = .EXEC,
        .machine = .RISCV,
        .version = 1,
        .entry = @intCast(address + prefix),
        .phoff = @sizeOf(Ehdr),
        .shoff = 0,
        .flags = .{ .int = 0 },
        .ehsize = @sizeOf(Ehdr),
        .phentsize = @sizeOf(Phdr),
        .phnum = 2,
        .shentsize = 0,
        .shnum = 0,
        .shstrndx = 0,
    }, .little);
    try writer.writeStruct(Phdr{
        .type = .LOAD,
        .offset = @sizeOf(Ehdr) + 2 * @sizeOf(Phdr),
        .vaddr = address,
        .paddr = address,
        .filesz = @intCast(prefix + @sizeOf(esp_image.AppDesc)),
        .memsz = @intCast(prefix + @sizeOf(esp_image.AppDesc)),
        .flags = .{ .R = true },
        .@"align" = 4,
    }, .little);
    try writer.writeStruct(Phdr{
        .type = .LOAD,
        .offset = elf.len - 4,
        .vaddr = address + 0x10000,
        .paddr = address + 0x10000,
        .filesz = 4,
        .memsz = 4,
        .flags = .{ .R = true, .X = true },
        .@"align" = 4,
    }, .little);
    try writer.splatByteAll(0, prefix);
    try writer.writeStruct(esp_image.AppDesc{}, .little);
    try writer.splatByteAll(0x5a, elf.len - writer.end);
    try tmp.dir.writeFile(io, .{ .sub_path = "app.elf", .data = &elf });

    try convert(io, gpa, tmp.dir, .{
        .chip_id = chip,
        .min_rev = min_rev,
        .max_rev = if (min_rev) |min| if (min == 0) 199 else 399 else null,
        .flash_freq = .@"40m",
        .flash_mode = .dio,
        .flash_size = .@"4mb",
        .segments = true,
    }, "app.elf", "app.bin");

    const image = try tmp.dir.readFileAlloc(io, "app.bin", gpa, .limited(0x20000));
    defer gpa.free(image);
    try std.testing.expectEqual(@as(u32, @intCast(address + prefix)), std.mem.readInt(u32, image[24..28], .little));
    var reader: std.Io.Reader = .fixed(image[app_offset..]);
    const app_desc = try reader.takeStruct(esp_image.AppDesc, .little);
    try std.testing.expectEqual(esp_image.AppDesc.MAGIC, app_desc.magic);
    var expected: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&elf, &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, &app_desc.app_elf_sha256);
}

test "app partition limit includes checksum alignment and optional digest" {
    const capacity = 0x100000;
    try check_partition_size(image_size(capacity - 1, false), capacity);
    try check_partition_size(image_size(capacity - 33, true), capacity);
    try std.testing.expectError(error.AppPartitionOverflow, check_partition_size(image_size(capacity - 32, true), capacity));
}

/// Merges address-sorted segments on their real lengths, then pads each to a
/// multiple of 4: the bootloader rejects any other length. A segment starting
/// at or before the previous one's padded end is merged, with any gap
/// zero-filled, so no padded segment overlaps the next and abutting segments
/// cost no extra segment header. Overlapping input is an error.
fn do_segment_merge(gpa: std.mem.Allocator, segment_list: *std.ArrayList(Segment)) !void {
    if (segment_list.items.len >= 2) {
        var i: usize = segment_list.items.len - 1;
        while (i > 0) : (i -= 1) {
            const seg_a = &segment_list.items[i - 1];
            const seg_b = segment_list.items[i];
            const end = seg_a.addr + seg_a.size;
            if (seg_b.addr < end) return error.OverlappingSegments;
            if (seg_b.addr <= seg_a.addr + std.mem.alignForward(usize, seg_a.size, 4)) {
                try seg_a.merge(gpa, seg_b);
                seg_b.deinit(gpa);
                _ = segment_list.orderedRemove(i);
            }
        }
    }
    for (segment_list.items) |*segment| try segment.pad_to_word(gpa);
}

const p4_flash_base = 0x40000000;
const p4_app_offset = esp_image.IMAGE_HEADER_LEN + esp_image.SEGMENT_HEADER_LEN;

pub const chips: std.enums.EnumMap(esp_image.ChipId, Chip) = .init(.{
    .esp32_c3 = .{
        .irom_map_start = 0x42000000,
        .irom_map_end = 0x42800000,
        .drom_map_start = 0x3C000000,
        .drom_map_end = 0x3C800000,
    },
    // The esp32c6 maps the instruction and the data view of the flash into the same address
    // space, so both windows are identical here.
    .esp32_c6 = .{
        .irom_map_start = 0x42000000,
        .irom_map_end = 0x42800000,
        .drom_map_start = 0x42000000,
        .drom_map_end = 0x42800000,
    },
    // ESP-IDF v6.1.1, components/soc/esp32h2/include/soc/soc.h:
    // IROM and DROM share the same window of 256 pages (64 KiB by default).
    .esp32_h2 = .{
        .irom_map_start = 0x42000000,
        .irom_map_end = 0x43000000,
        .drom_map_start = 0x42000000,
        .drom_map_end = 0x43000000,
    },
    // esptool v5.7.0, esptool/targets/esp32s31.py.
    .esp32_s31 = .{
        .irom_map_start = 0x40000000,
        .irom_map_end = 0x54000000,
        .drom_map_start = 0x40000000,
        .drom_map_end = 0x54000000,
    },
    // ESP-IDF v6.1.1 soc/esp32p4/include/soc/soc.h, app flash window.
    .esp32_p4 = .{
        .irom_map_start = p4_flash_base,
        .irom_map_end = 0x44000000,
        .drom_map_start = p4_flash_base,
        .drom_map_end = 0x44000000,
    },
});

fn set_efuse_block_limits(desc: *esp_image.AppDesc, chip: ChipId, args: CLI_Args) void {
    // IDF v6.1.1 esp_app_desc.c and P4 Kconfig.hw_support. Both P4
    // families permit eFuse block revisions 0 through 199, independent
    // of the chip revisions encoded in the extended image header.
    desc.min_efuse_blk_rev_full = if (chip == .esp32_p4) 0 else args.min_rev orelse 0;
    desc.max_efuse_blk_rev_full = if (chip == .esp32_p4) 199 else args.max_rev orelse 0xffff;
}

fn image_revisions(chip: ChipId, args: CLI_Args) error{ MissingP4RevisionLimits, InvalidP4RevisionLimits }!struct { min: u16, max: u16 } {
    if (chip == .esp32_p4) {
        const min = args.min_rev orelse return error.MissingP4RevisionLimits;
        const max = args.max_rev orelse return error.MissingP4RevisionLimits;
        if (!((min == 0 and max == 199) or (min == 300 and max == 399)))
            return error.InvalidP4RevisionLimits;
        return .{ .min = min, .max = max };
    }
    return .{ .min = args.min_rev orelse 0, .max = args.max_rev orelse default_max_revision(chip) };
}

fn default_max_revision(chip_id: ChipId) u16 {
    // ESP-IDF v6.1.1, esp_hw_support/port/esp32s31/Kconfig.hw_support.
    return if (chip_id == .esp32_s31) 99 else 0xffff;
}

const Chip = struct {
    irom_map_start: usize,
    irom_map_end: usize,
    drom_map_start: usize,
    drom_map_end: usize,
    supported_flash_mmu_page_sizes: ?[]const esp_image.Flash_MMU_PageSize = null,
};

const FileHeader = struct {
    number_of_segments: u8,
    flash_mode: esp_image.FlashMode,
    flash_size: esp_image.FlashSize,
    flash_speed_code: u4,
    entry_point: u32,

    pub fn write_to(self: FileHeader, writer: *std.Io.Writer) !void {
        try writer.writeAll(&.{
            0xE9,
            self.number_of_segments,
            @backingInt(self.flash_mode),
            (@as(u8, @backingInt(self.flash_size)) << 4) | self.flash_speed_code,
        });
        try writer.writeInt(u32, self.entry_point, .little);
    }
};

test "flash speed occupies the low header nibble with chip-specific encoding" {
    for ([_]struct { freq: FlashFreq, code: u4 }{
        .{ .freq = .@"64m", .code = 0xf },
        .{ .freq = .@"32m", .code = 0x0 },
        .{ .freq = .@"16m", .code = 0x2 },
    }) |case| {
        var bytes: [8]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        const header = FileHeader{
            .number_of_segments = 1,
            .flash_mode = .dio,
            .flash_size = .@"2mb",
            .flash_speed_code = case.freq.header_code(.esp32_h2).?,
            .entry_point = 0,
        };
        try header.write_to(&writer);
        try std.testing.expectEqual(@as(u8, 0x10) | case.code, writer.buffered()[3]);
        try std.testing.expectEqual(null, case.freq.header_code(.esp32_c3));
        try std.testing.expectEqual(null, case.freq.header_code(.esp32_c6));
    }
    for ([_]FlashFreq{ .@"40m", .@"26m", .@"20m", .@"80m" }, 0..) |freq, code| {
        try std.testing.expectEqual(null, freq.header_code(.esp32_h2));
        try std.testing.expectEqual(@as(?u4, @intCast(code)), freq.header_code(.esp32_c3));
        try std.testing.expectEqual(@as(?u4, @intCast(code)), freq.header_code(.esp32_c6));
    }
}

const ExtendedFileHeader = struct {
    pub const WP_Pin = enum(u8) {
        disabled = 0xee,
    };

    wp: WP_Pin,
    flash_pins_drive_settings: u24,
    chip_id: esp_image.ChipId,
    min_rev: u16,
    max_rev: u16,
    hash: bool,

    pub fn write_to(self: ExtendedFileHeader, writer: *std.Io.Writer) !void {
        try writer.writeByte(@backingInt(self.wp));
        try writer.writeInt(u24, self.flash_pins_drive_settings, .little);
        try writer.writeInt(u16, @backingInt(self.chip_id), .little);
        try writer.writeByte(0);
        try writer.writeInt(u16, self.min_rev, .little);
        try writer.writeInt(u16, self.max_rev, .little);
        try writer.writeAll(&.{ 0, 0, 0, 0 });
        try writer.writeByte(@intFromBool(self.hash));
    }
};

test "S31 image header matches the IDF bootloader format" {
    var bytes: [esp_image.IMAGE_HEADER_LEN]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try (FileHeader{
        .number_of_segments = 3,
        .flash_mode = .dio,
        .flash_size = .@"16mb",
        .flash_speed_code = FlashFreq.header_code(.@"80m", .esp32_s31).?,
        .entry_point = 0,
    }).write_to(&writer);
    try (ExtendedFileHeader{
        .wp = .disabled,
        .flash_pins_drive_settings = 0,
        .chip_id = .esp32_s31,
        .min_rev = CLI_Args.default.min_rev orelse 0,
        .max_rev = default_max_revision(.esp32_s31),
        .hash = true,
    }).write_to(&writer);
    try std.testing.expectEqualSlices(u8, &.{ 0xe9, 3, 2, 0x4f }, bytes[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x20, 0, 0, 0, 0, 99, 0 }, bytes[12..19]);
    try std.testing.expectEqual(@as(?u4, 0), FlashFreq.header_code(.@"40m", .esp32_s31));
    try std.testing.expectEqual(@as(?u4, 2), FlashFreq.header_code(.@"20m", .esp32_s31));
    try std.testing.expectEqual(null, FlashFreq.header_code(.@"26m", .esp32_s31));
}

test "P4 chip revision fields are independent of eFuse block revision" {
    try std.testing.expectError(error.MissingP4RevisionLimits, image_revisions(.esp32_p4, .{}));
    try std.testing.expectError(error.MissingP4RevisionLimits, image_revisions(.esp32_p4, .{ .max_rev = 199 }));
    try std.testing.expectError(error.MissingP4RevisionLimits, image_revisions(.esp32_p4, .{ .min_rev = 0 }));
    try std.testing.expectError(error.InvalidP4RevisionLimits, image_revisions(.esp32_p4, .{ .min_rev = 0, .max_rev = 399 }));
    const min_revs = [_]u16{ 0, 300 };
    const max_revs = [_]u16{ 199, 399 };
    for (min_revs, max_revs, [2][7]u8{
        .{ 0x12, 0, 0, 0, 0, 199, 0 },
        .{ 0x12, 0, 0, 44, 1, 143, 1 },
    }) |min_rev, max_rev, expected| {
        const revisions = try image_revisions(.esp32_p4, .{ .min_rev = min_rev, .max_rev = max_rev });
        var bytes: [16]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        try (ExtendedFileHeader{
            .wp = .disabled,
            .flash_pins_drive_settings = 0,
            .chip_id = .esp32_p4,
            .min_rev = revisions.min,
            .max_rev = revisions.max,
            .hash = true,
        }).write_to(&writer);
        try std.testing.expectEqualSlices(u8, &expected, bytes[4..11]);
        var desc: esp_image.AppDesc = .{};
        set_efuse_block_limits(&desc, .esp32_p4, .{ .min_rev = min_rev, .max_rev = max_rev });
        try std.testing.expectEqual(@as(u16, 0), desc.min_efuse_blk_rev_full);
        try std.testing.expectEqual(@as(u16, 199), desc.max_efuse_blk_rev_full);
    }
    try std.testing.expectEqual(@as(?u4, 0xf), FlashFreq.header_code(.@"80m", .esp32_p4));
}

const SegmentInfo = struct {
    addr: usize,
    file_offset: usize,
    size: usize,

    pub fn less_than(_: void, lhs: SegmentInfo, rhs: SegmentInfo) bool {
        return lhs.addr < rhs.addr;
    }
};

const Segment = struct {
    addr: usize,
    size: usize,
    data: []u8,

    pub fn init(gpa: std.mem.Allocator, segment_info: SegmentInfo, elf_file_reader: *std.Io.File.Reader) !Segment {
        try elf_file_reader.seekTo(segment_info.file_offset);

        // Real length: do_segment_merge pads after merging.
        const data = try gpa.alloc(u8, segment_info.size);
        errdefer gpa.free(data);

        try elf_file_reader.interface.readSliceAll(data);

        return .{
            .addr = segment_info.addr,
            .size = data.len,
            .data = data,
        };
    }

    pub fn init_padding(gpa: std.mem.Allocator, size: usize) !Segment {
        const data = try gpa.alloc(u8, size);
        errdefer gpa.free(data);
        @memset(data, 0);

        return .{
            .addr = 0,
            .size = size,
            .data = data,
        };
    }

    pub fn deinit(self: Segment, gpa: std.mem.Allocator) void {
        gpa.free(self.data);
    }

    pub fn get_flash_align_padding_len(self: Segment, file_pos: usize, flash_mmu_page_size: Flash_MMU_PageSize) ?usize {
        const align_to = flash_mmu_page_size.in_bytes();

        const align_past: i32 = @as(i32, @intCast(self.addr % align_to)) - esp_image.SEGMENT_HEADER_LEN;
        var pad_len: i32 = align_past + @as(i32, @intCast(align_to - file_pos % align_to));
        if (pad_len == 0 or pad_len == align_to) {
            return null;
        }

        pad_len -= esp_image.SEGMENT_HEADER_LEN;
        if (pad_len < 0) {
            pad_len += @intCast(align_to);
        }
        return @intCast(pad_len);
    }

    /// Appends `other`, which starts at or after this segment's end; the
    /// gap between them is zero-filled.
    pub fn merge(self: *Segment, gpa: std.mem.Allocator, other: Segment) !void {
        std.debug.assert(self.addr + self.size <= other.addr);

        const offset = other.addr - self.addr;
        const new_size = offset + other.size;
        self.data = try gpa.realloc(self.data, new_size);
        @memset(self.data[self.size..offset], 0);
        @memcpy(self.data[offset..], other.data[0..other.size]);
        self.size = new_size;
    }

    /// The bootloader rejects a segment whose length is not a multiple of 4.
    pub fn pad_to_word(self: *Segment, gpa: std.mem.Allocator) !void {
        const new_size = std.mem.alignForward(usize, self.size, 4);
        self.data = try gpa.realloc(self.data, new_size);
        @memset(self.data[self.size..], 0);
        self.size = new_size;
    }

    pub fn write_to(self: *Segment, gpa: std.mem.Allocator, writer: anytype, len: ?usize, checksum: *u8) !void {
        if (self.size != 0) {
            const consume_len = if (len) |consume_len| @min(self.size, consume_len) else self.size;
            try writer.writeInt(u32, @intCast(self.addr), .little);
            try writer.writeInt(u32, @intCast(consume_len), .little);
            try writer.writeAll(self.data[0..consume_len]);

            for (self.data[0..consume_len]) |byte| {
                checksum.* ^= byte;
            }

            const remaining_len = self.size - consume_len;
            @memmove(self.data[0..remaining_len], self.data[consume_len..self.size]);
            if (gpa.resize(self.data, remaining_len)) {
                self.data.len = remaining_len;
            }

            self.addr += consume_len;
            self.size = remaining_len;
        }
    }
};

fn test_segment(allocator: std.mem.Allocator, addr: usize, bytes: []const u8) !Segment {
    return .{ .addr = addr, .size = bytes.len, .data = try allocator.dupe(u8, bytes) };
}

test "do_segment_merge pads each segment to a multiple of 4" {
    const allocator = std.testing.allocator;

    // A length of 1 modulo 4 is the case `size + size % 4` left unaligned.
    for ([_]struct { bytes: []const u8, padded: []const u8 }{
        .{ .bytes = "abcd", .padded = "abcd" },
        .{ .bytes = "abcde", .padded = "abcde\x00\x00\x00" },
        .{ .bytes = "abcdef", .padded = "abcdef\x00\x00" },
        .{ .bytes = "abcdefg", .padded = "abcdefg\x00" },
    }) |case| {
        var segment_list: std.ArrayList(Segment) = .empty;
        defer segment_list.deinit(allocator);
        defer for (segment_list.items) |segment| segment.deinit(allocator);

        try segment_list.append(allocator, try test_segment(allocator, 0x3fc80000, case.bytes));
        try do_segment_merge(allocator, &segment_list);

        try std.testing.expectEqual(1, segment_list.items.len);
        try std.testing.expectEqual(case.padded.len, segment_list.items[0].size);
        try std.testing.expectEqualStrings(case.padded, segment_list.items[0].data);
    }
}

test "do_segment_merge joins a segment that starts at or before the previous one's padded end" {
    const allocator = std.testing.allocator;

    // Padding "abcde" to 8 bytes first would overlap a segment 1 or 2 bytes
    // after it; a segment 3 bytes after it starts exactly at the padded end.
    for ([_]struct { gap: usize, merged: []const u8 }{
        .{ .gap = 0, .merged = "abcdefgh" },
        .{ .gap = 1, .merged = "abcde\x00fghi\x00\x00" },
        .{ .gap = 2, .merged = "abcde\x00\x00fghi\x00" },
        .{ .gap = 3, .merged = "abcde\x00\x00\x00fghi" },
    }) |case| {
        var segment_list: std.ArrayList(Segment) = .empty;
        defer segment_list.deinit(allocator);
        defer for (segment_list.items) |segment| segment.deinit(allocator);

        try segment_list.append(allocator, try test_segment(allocator, 0x40380000, "abcde"));
        try segment_list.append(allocator, try test_segment(allocator, 0x40380005 + case.gap, if (case.gap == 0) "fgh" else "fghi"));
        try do_segment_merge(allocator, &segment_list);

        try std.testing.expectEqual(1, segment_list.items.len);
        try std.testing.expectEqual(0x40380000, segment_list.items[0].addr);
        try std.testing.expectEqualStrings(case.merged, segment_list.items[0].data);
    }
}

test "do_segment_merge keeps a segment that starts beyond the previous one's padded end" {
    const allocator = std.testing.allocator;

    // 0x40380009 is one byte past the padded end 0x40380008.
    for ([_]usize{ 0x40380009, 0x4038000c }) |addr| {
        var segment_list: std.ArrayList(Segment) = .empty;
        defer segment_list.deinit(allocator);
        defer for (segment_list.items) |segment| segment.deinit(allocator);

        try segment_list.append(allocator, try test_segment(allocator, 0x40380000, "abcde"));
        try segment_list.append(allocator, try test_segment(allocator, addr, "fghi"));
        try do_segment_merge(allocator, &segment_list);

        try std.testing.expectEqual(2, segment_list.items.len);
        try std.testing.expectEqualStrings("abcde\x00\x00\x00", segment_list.items[0].data);
        try std.testing.expectEqual(addr, segment_list.items[1].addr);
    }
}

test "do_segment_merge rejects overlapping segments" {
    const allocator = std.testing.allocator;

    var segment_list: std.ArrayList(Segment) = .empty;
    defer segment_list.deinit(allocator);
    defer for (segment_list.items) |segment| segment.deinit(allocator);

    try segment_list.append(allocator, try test_segment(allocator, 0x40380000, "abcdefgh"));
    try segment_list.append(allocator, try test_segment(allocator, 0x40380004, "ijkl"));
    try std.testing.expectError(error.OverlappingSegments, do_segment_merge(allocator, &segment_list));
}

test "Segment.get_padding_len" {
    var allocator = std.testing.allocator;
    const segment: Segment = .{
        .addr = 0x42000020,
        .size = 0x20,
        .data = try allocator.alloc(u8, 0x20),
    };
    defer segment.deinit(allocator);

    try std.testing.expectEqual(segment.get_flash_align_padding_len(0x9900, .@"64k"), 0x6710);
    try std.testing.expectEqual(segment.get_flash_align_padding_len(0xfff8, .@"64k"), 0x18);
    try std.testing.expectEqual(segment.get_flash_align_padding_len(0x10018, .@"64k"), null);
}

test "do_segment_merge" {
    var allocator = std.testing.allocator;

    var segment_list: std.ArrayList(Segment) = .empty;
    defer segment_list.deinit(allocator);
    defer for (segment_list.items) |segment| {
        segment.deinit(allocator);
    };

    try segment_list.append(allocator, .{
        .addr = 0x42000020,
        .size = 0x20,
        .data = try allocator.alloc(u8, 0x20),
    });
    try segment_list.append(allocator, .{
        .addr = 0x42000040,
        .size = 0x20,
        .data = try allocator.alloc(u8, 0x20),
    });

    @memset(segment_list.items[0].data, 'a');
    @memset(segment_list.items[1].data, 'b');

    try do_segment_merge(allocator, &segment_list);

    try std.testing.expectEqual(segment_list.items.len, 1);
    try std.testing.expectEqual(segment_list.items[0].addr, 0x42000020);
    try std.testing.expectEqual(segment_list.items[0].size, 0x40);
    try std.testing.expectEqualStrings(segment_list.items[0].data, &(@as([0x20]u8, @splat('a')) ++ @as([0x20]u8, @splat('b'))));
}

test "Segment.write_to keeps the tail of a segment split into a short first part" {
    const allocator = std.testing.allocator;
    var segment: Segment = .{
        .addr = 0x40380000,
        .size = 0x20,
        .data = try allocator.alloc(u8, 0x20),
    };
    defer segment.deinit(allocator);

    var expected: [0x20]u8 = undefined;
    for (&expected, 0..) |*byte, i| byte.* = @intCast(i);
    @memcpy(segment.data, &expected);

    var segment_data: std.Io.Writer.Allocating = .init(allocator);
    defer segment_data.deinit();
    const writer = &segment_data.writer;

    // 0x08 bytes written leave 0x18: the moved tail overlaps where it came from.
    var checksum: u8 = esp_image.CHECKSUM_XOR_BYTE;
    try segment.write_to(allocator, writer, 0x08, &checksum);

    try std.testing.expectEqual(0x40380008, segment.addr);
    try std.testing.expectEqual(0x18, segment.size);
    try std.testing.expectEqualSlices(u8, expected[0x08..], segment.data[0..segment.size]);

    try segment.write_to(allocator, writer, null, &checksum);

    const out = writer.buffered();
    try std.testing.expectEqual(0x40380000, std.mem.readInt(u32, out[0..4], .little));
    try std.testing.expectEqual(0x08, std.mem.readInt(u32, out[4..8], .little));
    try std.testing.expectEqualSlices(u8, expected[0..0x08], out[8..0x10]);
    try std.testing.expectEqual(0x40380008, std.mem.readInt(u32, out[0x10..0x14], .little));
    try std.testing.expectEqual(0x18, std.mem.readInt(u32, out[0x14..0x18], .little));
    try std.testing.expectEqualSlices(u8, expected[0x08..], out[0x18..0x30]);
    try std.testing.expectEqual(0x30, out.len);
}

test "Segment.write_to" {
    var allocator = std.testing.allocator;
    var segment: Segment = .{
        .addr = 0x42000020,
        .size = 0x20,
        .data = try allocator.alloc(u8, 0x20),
    };
    defer segment.deinit(allocator);

    @memset(segment.data, 'a');

    var segment_data: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer segment_data.deinit();

    const writer = &segment_data.writer;

    var checksum: u8 = esp_image.CHECKSUM_XOR_BYTE;
    try segment.write_to(allocator, writer, 0x10, &checksum);
    try segment.write_to(allocator, writer, null, &checksum);

    try std.testing.expectEqual(std.mem.readInt(u32, writer.buffered()[0..4], .little), 0x42000020);
    try std.testing.expectEqual(std.mem.readInt(u32, writer.buffered()[4..8], .little), 0x10);
    try std.testing.expectEqualStrings(writer.buffered()[8..24], &@as([16]u8, @splat('a')));
    try std.testing.expectEqual(std.mem.readInt(u32, writer.buffered()[24..28], .little), 0x42000030);
    try std.testing.expectEqual(std.mem.readInt(u32, writer.buffered()[28..32], .little), 0x10);
    try std.testing.expectEqualStrings(writer.buffered()[32..48], &@as([16]u8, @splat('a')));
    try std.testing.expectEqual(segment.size, 0);
}
