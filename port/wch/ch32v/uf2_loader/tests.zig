//! Host tests of the loader's boot decision, upload session and synthesized volume, against the C code
//! the loader is built from. docs/design/ch32v203-uf2-loader.md has the tables.
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const policy = @import("policy");
const c = @import("upload");
const volume = @import("volume");

const pin: u32 = 1 << 26;
const por: u32 = 1 << 27;
const sft: u32 = 1 << 28;
const iwdg: u32 = 1 << 29;
const wwdg: u32 = 1 << 30;
const lpwr: u32 = 1 << 31;

const Action = enum { loader, image, image_keep_flags, tap_wait };

fn action(value: anytype) !Action {
    if (value == policy.BOOT_LOADER) return .loader;
    if (value == policy.BOOT_IMAGE) return .image;
    if (value == policy.BOOT_IMAGE_KEEP_FLAGS) return .image_keep_flags;
    if (value == policy.BOOT_TAP_WAIT) return .tap_wait;
    return error.UnknownAction;
}

fn expect_boot(expected: Action, first_word: u32, request: u32, starts: u32, flags: u32) !void {
    try expectEqual(expected, try action(policy.boot_decide(first_word, request, starts, flags)));
}

const code: u32 = 0x0000_0297;

test "an empty image area always leads to the loader" {
    for ([_]u32{ 0, policy.REQUEST_NEW_IMAGE, policy.REQUEST_IMAGE, policy.REQUEST_LOADER }) |request|
        try expect_boot(.loader, policy.ERASED_WORD, request, 0, por | pin);
}

test "requests decide before the reset flags" {
    try expect_boot(.loader, code, policy.REQUEST_LOADER, 0, sft | pin);
    try expect_boot(.image, code, policy.REQUEST_NEW_IMAGE, 9, sft | iwdg);
    try expect_boot(.image_keep_flags, code, policy.REQUEST_IMAGE, 3, iwdg | pin);
    // An unknown value is no request.
    try expect_boot(.image, code, 0xffff, 0, por | pin);
}

test "starts in a row without the host lead to the loader" {
    for ([_]u32{ 0, policy.REQUEST_IMAGE }) |request| {
        for ([_]u32{ policy.MAX_STARTS, 0xffff }) |starts|
            try expect_boot(.loader, code, request, starts, por | pin);
    }
    try expect_boot(.image, code, 0, policy.MAX_STARTS - 1, wwdg | pin);
}

test "reset flags without a request" {
    try expect_boot(.image, code, 0, 0, 0);
    try expect_boot(.image, code, 0, 0, por | pin);
    try expect_boot(.image, code, 0, 0, sft | pin);
    try expect_boot(.image, code, 0, 0, wwdg | pin);
    try expect_boot(.image, code, 0, 0, lpwr | pin);
    try expect_boot(.tap_wait, code, 0, 0, pin);
    try expect_boot(.loader, code, 0, 0, iwdg);
    try expect_boot(.loader, code, 0, 0, iwdg | pin | sft);
}

// Flash behind the upload session.

const page_words = c.PAGE_WORDS;
const Page = [page_words]u32;
const pages = c.FLASH_SIZE / c.PAGE_SIZE;
const image_page = c.LOADER_SIZE / c.PAGE_SIZE;

var flash: [pages]Page = undefined;
/// Erases and programs in order, for the tests that check it.
var operations: std.ArrayList(Operation) = .empty;
var operation_buffer: [64]Operation = undefined;
var bad_program: ?usize = null;
var bad_erase: ?usize = null;

const Operation = union(enum) { erase: usize, program: usize };

fn page_index(address: u32) usize {
    std.debug.assert(address % c.PAGE_SIZE == 0);
    const page = (address - c.FLASH_BASE) / c.PAGE_SIZE;
    std.debug.assert(page >= image_page and page < pages);
    return page;
}

export fn flash_erase(address: u32) bool {
    const page = page_index(address);
    operations.appendBounded(.{ .erase = page }) catch {};
    if (bad_erase == page) return false;
    flash[page] = @splat(policy.ERASED_WORD);
    return true;
}

export fn flash_program(address: u32, data: *const Page) bool {
    const page = page_index(address);
    operations.appendBounded(.{ .program = page }) catch {};
    for (flash[page]) |word| std.debug.assert(word == policy.ERASED_WORD);
    flash[page] = data.*;
    if (bad_program == page) flash[page][5] ^= 1;
    return flash_matches(address, data);
}

export fn flash_matches(address: u32, data: *const Page) bool {
    return std.mem.eql(u32, &flash[page_index(address)], data);
}

const Fixture = struct {
    upload: c.struct_upload,

    /// An old image is in flash.
    fn init() Fixture {
        for (&flash) |*page| page.* = @splat(0x1111_1111);
        operations = .initBuffer(&operation_buffer);
        bad_program = null;
        bad_erase = null;
        var fixture: Fixture = .{ .upload = undefined };
        c.upload_init(&fixture.upload);
        return fixture;
    }

    fn send(self: *Fixture, sector: Sector, now_ms: u32) bool {
        return c.upload_sector(&self.upload, &sector, now_ms) == c.UPLOAD_OK;
    }

    fn started(self: *Fixture) bool {
        return self.upload.complete;
    }

    fn empty() bool {
        return flash[image_page][0] == policy.ERASED_WORD;
    }
};

const Sector = [c.SECTOR_WORDS]u32;

/// Block `number` of a file whose first block goes to the first page of the image area.
fn block(number: u32, total: u32, seed: u32) Sector {
    var sector: Sector = @splat(0);
    sector[0] = 0x0a32_4655;
    sector[1] = 0x9e5d_5157;
    sector[2] = 0x2000;
    sector[3] = c.LOADER_SIZE + number * c.PAGE_SIZE;
    sector[4] = c.PAGE_SIZE;
    sector[5] = number;
    sector[6] = total;
    sector[7] = c.UF2_FAMILY;
    sector[8..][0..page_words].* = content(number, seed);
    sector[c.SECTOR_WORDS - 1] = 0x0ab1_6f30;
    return sector;
}

fn content(number: u32, seed: u32) Page {
    var page: Page = undefined;
    for (&page, 0..) |*word, i| word.* = seed *% 0x9e37_79b1 +% number * 256 +% @as(u32, @intCast(i));
    return page;
}

fn expect_image(total: u32, seed: u32) !void {
    for (0..total) |i|
        try std.testing.expectEqualSlices(u32, &content(@intCast(i), seed), &flash[image_page + i]);
}

test "the first page is erased first and programmed last" {
    var fixture: Fixture = .init();
    for (0..3) |i| {
        try expect(!fixture.started());
        try expect(fixture.send(block(@intCast(i), 3, 1), 0));
    }
    try expect(fixture.started());
    try expect_image(3, 1);
    try std.testing.expectEqualDeep(&[_]Operation{
        .{ .erase = image_page },
        .{ .erase = image_page + 1 },
        .{ .program = image_page + 1 },
        .{ .erase = image_page + 2 },
        .{ .program = image_page + 2 },
        .{ .program = image_page },
    }, operations.items);
}

test "an image may fill the whole area, by alias or by flash address" {
    var fixture: Fixture = .init();
    for (0..c.MAX_BLOCKS) |i| {
        var sector = block(@intCast(i), c.MAX_BLOCKS, 2);
        if (i % 2 == 1) sector[3] += c.FLASH_BASE;
        try expect(fixture.send(sector, 0));
    }
    try expect(fixture.started());
    try expect_image(c.MAX_BLOCKS, 2);
}

test "sectors that are not UF2 blocks are ignored" {
    for ([_]usize{ 0, 1, c.SECTOR_WORDS - 1 }) |word| {
        var fixture: Fixture = .init();
        var sector = block(0, 1, 1);
        sector[word] ^= 1;
        try expect(fixture.send(sector, 0));
        try expectEqual(0, operations.items.len);
    }
}

test "blocks for another family are ignored" {
    var fixture: Fixture = .init();
    var other = block(0, 1, 1);
    other[7] ^= 1;
    try expect(fixture.send(other, 0));
    // No family, not for main flash, a file container.
    for ([_]u32{ 0, 0x2001, 0x3000 }) |flags| {
        var sector = block(0, 1, 1);
        sector[2] = flags;
        try expect(fixture.send(sector, 0));
    }
    try expectEqual(0, operations.items.len);
}

test "blocks that do not fit fail the write" {
    var fixture: Fixture = .init();
    for ([_]struct { word: usize, value: u32 }{
        .{ .word = 3, .value = 0 }, // An image without a loader.
        .{ .word = 3, .value = c.LOADER_SIZE - c.PAGE_SIZE },
        .{ .word = 3, .value = c.LOADER_SIZE + 4 },
        .{ .word = 3, .value = c.FLASH_SIZE },
        .{ .word = 3, .value = c.FLASH_BASE },
        .{ .word = 3, .value = c.FLASH_BASE + c.FLASH_SIZE },
        .{ .word = 3, .value = 0x2000_0000 },
        .{ .word = 3, .value = 0xffff_ff00 },
        .{ .word = 4, .value = 0 },
        .{ .word = 4, .value = 128 },
        .{ .word = 4, .value = 476 },
        .{ .word = 5, .value = 2 },
        .{ .word = 5, .value = 0xffff_ffff },
        .{ .word = 6, .value = 0 },
        .{ .word = 6, .value = c.MAX_BLOCKS + 1 },
        .{ .word = 6, .value = 0xffff_ffff },
    }) |case| {
        var sector = block(0, 2, 1);
        sector[case.word] = case.value;
        try expect(!fixture.send(sector, 0));
    }
    try expectEqual(0, operations.items.len);
}

test "no block of a file for another address costs the installed image" {
    const total = 2 * image_page;
    for (0..total) |i| {
        // Each block arrives first once. Half of them have addresses in the image area.
        var fixture: Fixture = .init();
        var sector = block(@intCast(i), total, 1);
        sector[3] -= c.LOADER_SIZE;
        try expect(!fixture.send(sector, 0));
        try expectEqual(0, operations.items.len);
    }
}

test "a file may leave pages out" {
    var fixture: Fixture = .init();
    var last = block(1, 2, 1);
    last[3] += 5 * c.PAGE_SIZE;
    try expect(fixture.send(last, 0));
    try expect(fixture.send(block(0, 2, 1), 0));
    try expect(fixture.started());
    try std.testing.expectEqualSlices(u32, &content(1, 1), &flash[image_page + 6]);
}

test "any order and repeats" {
    var fixture: Fixture = .init();
    for ([_]u32{ 3, 1, 1, 4, 3, 0, 1 }) |number|
        try expect(fixture.send(block(number, 5, 3), 0));
    try expect(!fixture.started());
    try expect(Fixture.empty());
    try expect(fixture.send(block(2, 5, 3), 0));
    try expect(fixture.started());
    try expect_image(5, 3);
    // The host may write a block again before the reset.
    const count = operations.items.len;
    for ([_]u32{ 0, 2 }) |number| try expect(fixture.send(block(number, 5, 3), 0));
    try expectEqual(count, operations.items.len);
}

test "block 0 again starts a new copy" {
    var fixture: Fixture = .init();
    for (0..3) |i| try expect(fixture.send(block(@intCast(i), 4, 1), 0));
    for (0..3) |i| try expect(fixture.send(block(@intCast(i), 4, 2), 1));
    try expect(!fixture.started());
    try expect(fixture.send(block(3, 4, 2), 1));
    try expect(fixture.started());
    try expect_image(4, 2);
}

test "another total starts a new copy" {
    var fixture: Fixture = .init();
    for (0..3) |i| try expect(fixture.send(block(@intCast(i), 4, 1), 0));
    for (0..3) |i| try expect(fixture.send(block(@intCast(i), 3, 2), 0));
    try expect(fixture.started());
    try expect_image(3, 2);
}

test "a counted block with other content fails and drops the session" {
    var fixture: Fixture = .init();
    for (0..3) |i| try expect(fixture.send(block(@intCast(i), 4, 1), 0));
    try expect(!fixture.send(block(1, 4, 2), 0));
    // What the broken copy counted is gone.
    try expect(fixture.send(block(3, 4, 2), 0));
    try expect(!fixture.started());
    try expect(Fixture.empty());
    for (0..3) |i| try expect(fixture.send(block(@intCast(i), 4, 2), 0));
    try expect(fixture.started());
    try expect_image(4, 2);
}

test "a session ends after a minute without a block" {
    var fixture: Fixture = .init();
    const start: u32 = 0xffff_ff00; // The millisecond count may wrap.
    try expect(fixture.send(block(0, 3, 1), start));
    try expect(fixture.send(block(1, 3, 1), start +% c.SESSION_TIMEOUT_MS));
    const later = start +% (2 * c.SESSION_TIMEOUT_MS + 1);
    try expect(fixture.send(block(2, 3, 1), later));
    try expect(!fixture.started());
    try expect(Fixture.empty());
    for (0..2) |i| try expect(fixture.send(block(@intCast(i), 3, 1), later));
    try expect(fixture.started());
}

test "a file without the first page never starts" {
    var fixture: Fixture = .init();
    for (0..2) |i| {
        var sector = block(@intCast(i), 2, 1);
        sector[3] += c.PAGE_SIZE;
        try expectEqual(i == 0, fixture.send(sector, 0));
    }
    try expect(!fixture.started());
    try expect(Fixture.empty());
}

test "a page that does not verify is not counted" {
    var fixture: Fixture = .init();
    try expect(fixture.send(block(0, 3, 1), 0));
    bad_program = image_page + 1;
    try expect(!fixture.send(block(1, 3, 1), 0));
    bad_program = null;
    bad_erase = image_page + 2;
    try expect(!fixture.send(block(2, 3, 1), 0));
    bad_erase = null;
    try expect(fixture.send(block(2, 3, 1), 0));
    try expect(!fixture.started());
    try expect(fixture.send(block(1, 3, 1), 0));
    try expect(fixture.started());
    try expect_image(3, 1);
}

test "a first page that does not verify is erased again" {
    var fixture: Fixture = .init();
    bad_program = image_page;
    try expect(fixture.send(block(0, 2, 1), 0));
    try expect(!fixture.send(block(1, 2, 1), 0));
    try expect(!fixture.started());
    try expect(Fixture.empty());
}

test "nothing is programmed while the first page cannot be erased" {
    var fixture: Fixture = .init();
    bad_erase = image_page;
    try expect(!fixture.send(block(1, 2, 1), 0));
    try std.testing.expectEqualDeep(&[_]Operation{.{ .erase = image_page }}, operations.items);
}

// The synthesized volume.

/// A FAT date: the day in bits 0-4 from 1, the month in bits 5-8 from 1, the year since 1980 above
/// (Microsoft FAT specification, fatgen103, "Date and Time Formats"). FastFAT turns a date that is
/// not a day of the calendar into time 0, the year 1601 (fastfat timesup.c, FatFatDateToNtTime).
fn valid_date(value: u16) bool {
    const day = value & 0x1f;
    const month = (value >> 5) & 0xf;
    const year = 1980 + (value >> 9);
    if (month < 1 or month > 12) return false;
    const leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
    const days = [12]u16{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return day >= 1 and day <= days[month - 1];
}

/// A FAT time: two-second count in bits 0-4, minutes in bits 5-10, hours above.
fn valid_time(value: u16) bool {
    return value & 0x1f <= 29 and (value >> 5) & 0x3f <= 59 and value >> 11 <= 23;
}

test "every directory entry has a valid date and time" {
    for (0..volume.ROOT_DIR_USED) |i| {
        const entry = volume.ROOT_DIR[i * volume.DIRENT_SIZE ..][0..volume.DIRENT_SIZE];
        // Creation, last access and last write date.
        for ([_]usize{ 16, 18, 24 }) |offset|
            try expect(valid_date(std.mem.readInt(u16, entry[offset..][0..2], .little)));
        // Creation and last write time.
        for ([_]usize{ 14, 22 }) |offset|
            try expect(valid_time(std.mem.readInt(u16, entry[offset..][0..2], .little)));
    }
}
