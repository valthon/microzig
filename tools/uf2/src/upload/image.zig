//! What the uploader has to know about a UF2 file.

const std = @import("std");
const uf2 = @import("uf2");
const Chip = @import("chip.zig").Chip;

const Block = uf2.Block;
const FamilyId = uf2.FamilyId;

pub const Image = struct {
    bytes: []const u8,
    parts: []const Part,

    /// The blocks for one chip family.
    pub const Part = struct {
        /// Null for the blocks that name no family.
        family: ?FamilyId,
        /// The offset of the block that completes the image. No loader of this family starts the
        /// image before it has this block. Null if blocks are missing.
        last_block: ?usize,

        fn is_for(part: Part, chip: Chip) bool {
            return chip.takes(part.family orelse return false);
        }
    };

    /// The result refers to `bytes`.
    pub fn parse(arena: std.mem.Allocator, bytes: []const u8) !Image {
        if (bytes.len == 0 or bytes.len % @sizeOf(Block) != 0) return error.NotUf2;
        const block_count = bytes.len / @sizeOf(Block);

        // Files are numbered per family or over all their blocks. Follow both.
        var per_family: std.array_hash_map.Auto(?FamilyId, Numbering) = .empty;
        var whole_file: Numbering = try .init(arena, block_count);

        var reader: std.Io.Reader = .fixed(bytes);
        var offset: usize = 0;
        while (offset < bytes.len) : (offset += @sizeOf(Block)) {
            const block = try reader.takeStruct(Block, .little);
            const expected: Block = .{
                .flags = undefined,
                .target_addr = undefined,
                .payload_size = undefined,
                .block_number = undefined,
                .total_blocks = undefined,
                .file_size_or_family_id = undefined,
                .data = undefined,
            };
            if (block.magic_start1 != expected.magic_start1 or
                block.magic_start2 != expected.magic_start2 or
                block.magic_end != expected.magic_end) return error.NotUf2;

            const family: ?FamilyId = if (block.flags.family_id_present) block.file_size_or_family_id.family_id else null;
            if (is_erratum_block(family, block)) continue;
            const entry = try per_family.getOrPut(arena, family);
            if (!entry.found_existing) entry.value_ptr.* = try .init(arena, block_count);
            entry.value_ptr.add(block, offset);
            if (block.total_blocks == block_count) whole_file.add(block, offset);
        }

        const parts = try arena.alloc(Part, per_family.count());
        var complete = false;
        for (parts, per_family.keys(), per_family.values()) |*part, family, numbering| {
            part.* = .{ .family = family, .last_block = numbering.last_block orelse whole_file.last_block };
            if (part.last_block != null) complete = true;
        }
        if (!complete) return error.Truncated;
        return .{ .bytes = bytes, .parts = parts };
    }

    /// Whether the file has blocks for this chip.
    pub fn is_for(image: Image, chip: Chip) bool {
        for (image.parts) |part| if (part.is_for(chip)) return true;
        return false;
    }

    /// The offset at which the loader of this chip can have its whole image. Every image for the chip
    /// has to be complete. If the chip is unknown or the file has nothing for it, all images count.
    pub fn last_block(image: Image, chip: ?Chip) error{Truncated}!usize {
        const known: ?Chip = if (chip != null and image.is_for(chip.?)) chip else null;
        var first: ?usize = null;
        for (image.parts) |part| {
            if (known) |wanted| if (!part.is_for(wanted)) continue;
            const offset = part.last_block orelse return error.Truncated;
            first = @min(first orelse offset, offset);
        }
        return first orelse error.Truncated;
    }
};

/// The workaround for erratum RP2350-E10: a block of its own, which claims a second one that does not exist.
/// picotool writes it and recognizes it by the same fields.
fn is_erratum_block(family: ?FamilyId, block: Block) bool {
    return family == .RP2XXX_ABSOLUTE and block.block_number == 0 and block.total_blocks == 2 and
        block.payload_size == 256 and std.mem.allEqual(u8, block.data[0..256], 0xef);
}

/// Follows which of the blocks 0 to `total` - 1 a file has.
const Numbering = struct {
    seen: std.bit_set.Dynamic,
    /// What the first block says. Blocks that say otherwise belong to another image.
    total: ?u32 = null,
    count: u32 = 0,
    last_block: ?usize = null,

    fn init(arena: std.mem.Allocator, block_count: usize) !Numbering {
        return .{ .seen = try .initEmpty(arena, block_count) };
    }

    fn add(numbering: *Numbering, block: Block, offset: usize) void {
        const number = block.block_number;
        const total = numbering.total orelse block.total_blocks;
        numbering.total = total;
        if (block.total_blocks != total) return;
        // An image with more blocks than the file cannot be complete.
        if (number >= total or number >= numbering.seen.capacity()) return;
        if (numbering.seen.isSet(number)) return;
        numbering.seen.set(number);
        numbering.count += 1;
        if (numbering.last_block == null and numbering.count == total) numbering.last_block = offset;
    }
};

fn test_block(family_id: ?FamilyId, block_number: u32, total_blocks: u32) Block {
    return .{
        .flags = .{
            .not_main_flash = false,
            .file_container = false,
            .family_id_present = family_id != null,
            .md5_checksum_present = false,
            .extension_tags_present = false,
        },
        .target_addr = 0x10000000 + 256 * block_number,
        .payload_size = 256,
        .block_number = block_number,
        .total_blocks = total_blocks,
        .file_size_or_family_id = .{ .family_id = family_id orelse @fromBackingInt(0) },
        .data = @splat(0),
    };
}

fn test_parse(arena: std.mem.Allocator, blocks: []const Block) !Image {
    var writer: std.Io.Writer.Allocating = .init(arena);
    for (blocks) |block| try writer.writer.writeStruct(block, .little);
    return .parse(arena, writer.written());
}

test "the last block of an image" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = try test_parse(arena, &.{ test_block(.RP2040, 0, 2), test_block(.RP2040, 1, 2) });
    try std.testing.expectEqual(512, plain.last_block(.rp2040));
    try std.testing.expectEqual(512, plain.last_block(null));
    try std.testing.expect(plain.is_for(.rp2040));
    try std.testing.expect(!plain.is_for(.rp2350));

    const no_family = try test_parse(arena, &.{ test_block(null, 0, 2), test_block(null, 1, 2) });
    try std.testing.expectEqual(512, no_family.last_block(.rp2040));
    try std.testing.expect(!no_family.is_for(.rp2040));

    // Two images in one file, each numbered on its own: a loader leaves after its own.
    const joined = try test_parse(arena, &.{
        test_block(.RP2040, 0, 2),       test_block(.RP2040, 1, 2),
        test_block(.RP2350_ARM_S, 0, 2), test_block(.RP2350_ARM_S, 1, 2),
    });
    try std.testing.expectEqual(512, joined.last_block(.rp2040));
    try std.testing.expectEqual(3 * 512, joined.last_block(.rp2350));

    // Two images numbered over the whole file, as `uf2.Archive` writes them.
    const archive = try test_parse(arena, &.{ test_block(.RP2040, 0, 2), test_block(.RP2350_ARM_S, 1, 2) });
    try std.testing.expectEqual(512, archive.last_block(.rp2040));
    try std.testing.expectEqual(512, archive.last_block(.rp2350));

    var erratum_block = test_block(.RP2XXX_ABSOLUTE, 0, 2);
    @memset(erratum_block.data[0..256], 0xef);
    const with_erratum_block = try test_parse(arena, &.{
        erratum_block,                   test_block(.RP2350_ARM_S, 0, 3),
        test_block(.RP2350_ARM_S, 1, 3), test_block(.RP2350_ARM_S, 2, 3),
    });
    try std.testing.expectEqual(3 * 512, with_erratum_block.last_block(.rp2350));
    try std.testing.expectEqual(3 * 512, with_erratum_block.last_block(null));

    const absolute_is_truncated = try test_parse(arena, &.{ test_block(.RP2040, 0, 1), test_block(.RP2XXX_ABSOLUTE, 0, 3), test_block(.RP2XXX_ABSOLUTE, 1, 3) });
    try std.testing.expectError(error.Truncated, absolute_is_truncated.last_block(null));

    const second_is_truncated = try test_parse(arena, &.{
        test_block(.RP2040, 0, 2),       test_block(.RP2040, 1, 2),
        test_block(.RP2350_ARM_S, 0, 2),
    });
    try std.testing.expectEqual(512, second_is_truncated.last_block(.rp2040));
    try std.testing.expectError(error.Truncated, second_is_truncated.last_block(.rp2350));
    // Two images for one chip: it is not known which one the board would run.
    const riscv_is_truncated = try test_parse(arena, &.{ test_block(.RP2350_ARM_S, 0, 1), test_block(.RP2350_RISCV, 0, 2) });
    try std.testing.expectError(error.Truncated, riscv_is_truncated.last_block(.rp2350));
    // The missing blocks can be the ones for this board.
    try std.testing.expectError(error.Truncated, second_is_truncated.last_block(null));
}

test "files that are no complete UF2 image" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectError(error.NotUf2, Image.parse(arena, ""));
    try std.testing.expectError(error.NotUf2, Image.parse(arena, "\x7fELF"));
    try std.testing.expectError(error.NotUf2, Image.parse(arena, &@as([512]u8, @splat(0))));
    try std.testing.expectError(error.Truncated, test_parse(arena, &.{ test_block(.RP2040, 0, 3), test_block(.RP2040, 1, 3) }));
    // One block twice does not make up for the missing one.
    try std.testing.expectError(error.Truncated, test_parse(arena, &.{ test_block(.RP2040, 0, 2), test_block(.RP2040, 0, 2) }));
    // Nor does a block of another image.
    try std.testing.expectError(error.Truncated, test_parse(arena, &.{ test_block(.RP2040, 2, 3), test_block(.RP2040, 1, 2), test_block(.RP2040, 1, 2) }));
}
