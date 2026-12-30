//! Host tests of the loader's boot decision, upload session and flash sequences, and of its
//! updater, against the C code they are built from. docs/design/ch32v203-uf2-loader.md and
//! docs/design/ch32v203-uf2-loader-update.md have the tables.
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const policy = @import("policy");
const c = @import("upload");
const u = @import("update");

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

// Flash behind the upload session, and behind the updater.

const page_words = c.PAGE_WORDS;
const Page = [page_words]u32;
const pages = c.FLASH_SIZE / c.PAGE_SIZE;
const image_page = c.LOADER_SIZE / c.PAGE_SIZE;

var flash: [pages]Page = undefined;
/// Erases and programs in order, for the tests that check it.
var operations: std.ArrayList(Operation) = .empty;
var operation_buffer: [512]Operation = undefined;
var bad_program: ?usize = null;
var bad_erase: ?usize = null;
/// The next this many erases or programs of a page fail.
var failing_erases: [pages]u32 = @splat(0);
var failing_programs: [pages]u32 = @splat(0);

const Operation = union(enum) { erase: usize, program: usize };

fn page_index(address: u32) usize {
    std.debug.assert(address % c.PAGE_SIZE == 0);
    const page = (address - c.FLASH_BASE) / c.PAGE_SIZE;
    std.debug.assert(page < pages);
    // The upload writes only the image area, the updater only the loader and its own first page.
    if (updating)
        std.debug.assert(page <= image_page)
    else
        std.debug.assert(page >= image_page);
    return page;
}

/// Whether the flash operation may go ahead; counts it against the next cut.
fn operation_starts(start: u32, ticks: u32) bool {
    if (!updating) return true;
    // Fed before each operation, whose deadline counts from that feed.
    std.debug.assert(board.fed);
    board.fed = false;
    std.debug.assert(start == board.feeds and ticks == u.UPDATE_DEADLINE_TICKS);
    return board.powered;
}

fn operation_ends() void {
    if (!updating) return;
    board.run_operations += 1;
    board.cut_now();
}

export fn flash_erase(address: u32, start: u32, ticks: u32) bool {
    const page = page_index(address);
    if (!operation_starts(start, ticks)) return false;
    defer operation_ends();
    operations.appendBounded(.{ .erase = page }) catch {};
    if (bad_erase == page) return false;
    if (failing_erases[page] > 0) {
        failing_erases[page] -= 1;
        return false;
    }
    flash[page] = @splat(policy.ERASED_WORD);
    return true;
}

export fn flash_program(address: u32, data: *const Page, start: u32, ticks: u32) bool {
    const page = page_index(address);
    if (!operation_starts(start, ticks)) return false;
    defer operation_ends();
    operations.appendBounded(.{ .program = page }) catch {};
    for (flash[page]) |word| std.debug.assert(word == policy.ERASED_WORD);
    flash[page] = data.*;
    if (bad_program == page) flash[page][5] ^= 1;
    if (failing_programs[page] > 0) {
        failing_programs[page] -= 1;
        flash[page][7] ^= 1;
    }
    return flash_matches(address, data);
}

export fn flash_matches(address: u32, data: *const Page) bool {
    return std.mem.eql(u32, &flash[page_index(address)], data);
}

fn reset_flash() void {
    for (&flash) |*page| page.* = @splat(0x1111_1111);
    operations = .initBuffer(&operation_buffer);
    bad_program = null;
    bad_erase = null;
    failing_erases = @splat(0);
    failing_programs = @splat(0);
    updating = false;
}

const Fixture = struct {
    upload: c.struct_upload,

    /// An old image is in flash.
    fn init() Fixture {
        reset_flash();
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

// The updater, against check.c and update.c with the fake flash above.

var updating = false;

const loader_words = u.LOADER_WORDS;
const loader_pages = u.LOADER_PAGES;
const record_word = 0x1fe0 / 4;
const board_line = "Board-ID: CH32V203G6-QTPy\n";

/// The chip around the updater, and the faults the tests give it.
const board = struct {
    var regs: u.struct_update_board = undefined;
    var powered = true;
    /// Run i of update_run loses power after cuts[i] of its flash operations.
    var cuts: []const usize = &.{};
    var runs: usize = 0;
    var run_operations: usize = 0;
    var feeds: u32 = 0;
    var fed = false;
    var resumes: u32 = 0;
    var guarded: ?bool = null;
    var resume_setups: u32 = 0;
    var watchdog_starts: u32 = 0;
    var lsi = true;
    /// The supply reads low at these readings, counted over all runs.
    var low: []const usize = &.{};
    /// The number of operations done at each reading.
    var readings: std.ArrayList(usize) = .empty;
    var reading_buffer: [512]usize = undefined;

    fn cut_now() void {
        if (runs < cuts.len and run_operations == cuts[runs]) powered = false;
    }
};

export fn update_supply_ok() bool {
    const reading = board.readings.items.len;
    board.readings.appendBounded(operations.items.len) catch unreachable;
    if (!board.powered) return false;
    return std.mem.indexOfScalar(usize, board.low, reading) == null;
}

export fn update_feed() u32 {
    board.feeds += 1;
    board.fed = true;
    return board.feeds;
}

export fn update_resumes() u32 {
    return board.resumes;
}

export fn update_set_resumes(count: u32) void {
    if (board.powered) board.resumes = count;
}

export fn update_resume_setup() void {
    board.resume_setups += 1;
}

export fn update_guard(guarded: bool) void {
    board.guarded = guarded;
}

export fn watchdog_start() bool {
    board.watchdog_starts += 1;
    return board.lsi;
}

var payload: [loader_words]u32 = undefined;
var payload_crc: ?u32 = null;
var old: [loader_words]u32 = undefined;
var stub: Page = undefined;
const updater_page: Page = @splat(0x0000_006f);

const good_board: u.struct_update_board = .{ .flash_kib = 32, .chip_id = 0x2036_0510, .obr = 1 << 2, .wpr = 0xffff_ffff };

fn loader_page(data: *const [loader_words]u32, page: usize) *const Page {
    return data[page * page_words ..][0..page_words];
}

fn set_record(data: *[loader_words]u32, board_id: []const u8) void {
    const record = data[record_word..][0..8];
    record[0] = 0x4c32_4655;
    record[1] = 1;
    record[2] = 1 << 16 | 1 << 8;
    const id = std.mem.sliceAsBytes(record[3..7]);
    @memset(id, 0);
    @memcpy(id[0..board_id.len], board_id);
    record[7] = policy.ERASED_WORD;
}

fn set_bytes(data: *[loader_words]u32, offset: usize, bytes: []const u8) void {
    @memcpy(std.mem.sliceAsBytes(data)[offset..][0..bytes.len], bytes);
}

fn install(data: *const [loader_words]u32) void {
    for (0..loader_pages) |page| flash[page] = loader_page(data, page).*;
}

/// The old loader, with the board line and no record, installed and starting the updater.
fn update_init() void {
    reset_flash();
    updating = true;
    board.regs = good_board;
    board.powered = true;
    board.cuts = &.{};
    board.runs = 0;
    board.feeds = 0;
    board.fed = false;
    board.resumes = 0;
    board.guarded = null;
    board.resume_setups = 0;
    board.watchdog_starts = 0;
    board.lsi = true;
    board.low = &.{};
    board.readings = .initBuffer(&board.reading_buffer);
    for (0..loader_pages) |page| {
        payload[page * page_words ..][0..page_words].* = content(@intCast(page), 7);
        old[page * page_words ..][0..page_words].* = content(@intCast(page), 8);
    }
    set_record(&payload, "CH32V203G6-QTPy");
    set_bytes(&old, 0x1000, board_line);
    payload_crc = null;
    stub = content(0, 9);
    install(&old);
    flash[image_page] = updater_page;
}

fn image() u.struct_update_image {
    return .{
        .installed = &flash[0],
        .payload = &payload,
        .payload_size = c.LOADER_SIZE,
        .payload_crc = payload_crc orelse std.hash.Crc32.hash(std.mem.sliceAsBytes(&payload)),
        .stub = &stub,
    };
}

fn check() u.enum_update_verdict {
    const data = image();
    return u.update_check(&board.regs, &data);
}

const End = enum { reset, stop, limit };

fn run(entry: u.enum_update_entry) End {
    board.run_operations = 0;
    board.powered = true;
    board.cut_now();
    const data = image();
    const end = u.update_run(entry, &board.regs, &data);
    board.runs += 1;
    board.powered = true;
    if (end == u.UPDATE_RESET) return .reset;
    if (end == u.UPDATE_STOP) return .stop;
    std.debug.assert(end == u.UPDATE_LIMIT);
    return .limit;
}

const Outcome = enum { loader, boot0, limit };

/// Runs the updater from the state flash is in, and again after each reset, until a loader
/// finds an empty image area, page 0 holds no loader and no stub, or the limit is reached.
/// The loaders' start count and tap wait are the emulator's to test.
fn boot() !Outcome {
    for (0..40) |_| {
        const entry: u.enum_update_entry = if (std.mem.eql(u32, &flash[0], &stub))
            u.UPDATE_RESUME
        else if (std.mem.eql(u32, &flash[0], loader_page(&payload, 0)) or std.mem.eql(u32, &flash[0], loader_page(&old, 0))) blk: {
            if (flash[image_page][0] == policy.ERASED_WORD) return .loader;
            break :blk u.UPDATE_START;
        } else return .boot0;
        if (run(entry) == .limit) return .limit;
    }
    return error.NoEnd;
}

fn expect_new_loader() !void {
    for (0..loader_pages) |page| try std.testing.expectEqualSlices(u32, loader_page(&payload, page), &flash[page]);
    try expectEqual(policy.ERASED_WORD, flash[image_page][0]);
}

fn expect_operations(expected: []const Operation) !void {
    try std.testing.expectEqualDeep(expected, operations.items);
}

/// Erase and program of each page in `from` to 31.
fn page_operations(list: *std.ArrayList(Operation), from: usize, skip: []const usize) void {
    for (from..loader_pages) |page| {
        if (std.mem.indexOfScalar(usize, skip, page) != null) continue;
        list.appendAssumeCapacity(.{ .erase = page });
        list.appendAssumeCapacity(.{ .program = page });
    }
}

fn update_operations(buffer: []Operation, first: bool, skip: []const usize) []const Operation {
    var list: std.ArrayList(Operation) = .initBuffer(buffer);
    if (first) list.appendSliceAssumeCapacity(&.{ .{ .erase = 0 }, .{ .program = 0 } });
    page_operations(&list, 1, skip);
    list.appendSliceAssumeCapacity(&.{ .{ .erase = 0 }, .{ .program = 0 }, .{ .erase = image_page } });
    return list.items;
}

const Verdict = enum {
    flash_size,
    chip,
    option_bytes,
    hardware_watchdog,
    read_protection,
    write_protection,
    payload,
    installed,
    equal,
    go,
};

fn verdict() !Verdict {
    const value = check();
    inline for (.{
        .{ u.UPDATE_REFUSE_FLASH_SIZE, .flash_size },
        .{ u.UPDATE_REFUSE_CHIP, .chip },
        .{ u.UPDATE_REFUSE_OPTION_BYTES, .option_bytes },
        .{ u.UPDATE_REFUSE_HARDWARE_WATCHDOG, .hardware_watchdog },
        .{ u.UPDATE_REFUSE_READ_PROTECTION, .read_protection },
        .{ u.UPDATE_REFUSE_WRITE_PROTECTION, .write_protection },
        .{ u.UPDATE_REFUSE_PAYLOAD, .payload },
        .{ u.UPDATE_REFUSE_INSTALLED, .installed },
        .{ u.UPDATE_EQUAL, .equal },
        .{ u.UPDATE_GO, .go },
    }) |pair| if (value == pair[0]) return pair[1];
    return error.UnknownVerdict;
}

test "update_check: a valid board and an old loader go ahead" {
    update_init();
    try expectEqual(.go, try verdict());
}

test "update_check: one test per refuse row" {
    const Case = struct { expected: Verdict, field: enum { flash_kib, chip_id, obr, wpr }, value: u32 };
    for ([_]Case{
        .{ .expected = .flash_size, .field = .flash_kib, .value = 64 },
        .{ .expected = .flash_size, .field = .flash_kib, .value = 0 },
        .{ .expected = .chip, .field = .chip_id, .value = 0x2036_0511 },
        .{ .expected = .chip, .field = .chip_id, .value = 0x2035_0510 },
        .{ .expected = .chip, .field = .chip_id, .value = 0x3036_0510 },
        .{ .expected = .option_bytes, .field = .obr, .value = 1 << 2 | 1 },
        .{ .expected = .hardware_watchdog, .field = .obr, .value = 0 },
        .{ .expected = .read_protection, .field = .obr, .value = 1 << 2 | 1 << 1 },
        .{ .expected = .write_protection, .field = .wpr, .value = ~@as(u32, 1 << 0) },
        .{ .expected = .write_protection, .field = .wpr, .value = ~@as(u32, 1 << 1) },
        .{ .expected = .write_protection, .field = .wpr, .value = ~@as(u32, 1 << 2) },
    }) |case| {
        update_init();
        switch (case.field) {
            .flash_kib => board.regs.flash_kib = case.value,
            .chip_id => board.regs.chip_id = case.value,
            .obr => board.regs.obr = case.value,
            .wpr => board.regs.wpr = case.value,
        }
        try expectEqual(case.expected, try verdict());
    }
}

test "update_check: the chip ID's digit in bits 7 to 4 is not compared" {
    update_init();
    for ([_]u32{ 0x2036_0500, 0x2036_0590, 0x2036_05f0 }) |id| {
        board.regs.chip_id = id;
        try expectEqual(.go, try verdict());
    }
    for ([_]u32{ 0x2036_0501, 0x2036_051f, 0x2036_0610 }) |id| {
        board.regs.chip_id = id;
        try expectEqual(.chip, try verdict());
    }
}

test "update_check: the payload" {
    update_init();
    payload_crc = std.hash.Crc32.hash(std.mem.sliceAsBytes(&payload)) ^ 1;
    try expectEqual(.payload, try verdict());
    update_init();
    payload[record_word] ^= 1;
    try expectEqual(.payload, try verdict());
    update_init();
    set_record(&payload, "CH32V203G6-QTPx");
    try expectEqual(.payload, try verdict());
    update_init();
    var data = image();
    data.payload_size = c.LOADER_SIZE - 4;
    try expect(u.update_check(&board.regs, &data) == u.UPDATE_REFUSE_PAYLOAD);
}

test "update_check: the installed loader's record, or else its board line" {
    update_init();
    // A record for another board refuses, although the line is present.
    var other = old;
    set_record(&other, "CH32V203C8-Other");
    install(&other);
    try expectEqual(.installed, try verdict());
    // A record for this board is enough without the line.
    other = old;
    set_bytes(&other, 0x1000, "Board-XX");
    set_record(&other, "CH32V203G6-QTPy");
    install(&other);
    try expectEqual(.go, try verdict());
    // No record and no line.
    other = old;
    set_bytes(&other, 0x1000, "Board-XX");
    install(&other);
    try expectEqual(.installed, try verdict());
    // The line in another place, or across a page boundary.
    for ([_]usize{ 0, 0x1fe0 - board_line.len, 0x2ff }) |offset| {
        other = old;
        set_bytes(&other, 0x1000, "Board-XX");
        set_bytes(&other, offset, board_line);
        install(&other);
        try expectEqual(.go, try verdict());
    }
}

test "update_check: an equal loader finishes only" {
    update_init();
    install(&payload);
    try expectEqual(.equal, try verdict());
    try expectEqual(.reset, run(u.UPDATE_START));
    try expect_operations(&.{.{ .erase = image_page }});
}

test "update_check: the first matching row is the reason" {
    update_init();
    board.regs = .{ .flash_kib = 64, .chip_id = 0, .obr = 3, .wpr = 0 };
    payload_crc = 0;
    set_bytes(&old, 0x1000, "Board-XX");
    install(&old);
    // Each row matches until it is fixed, and then the next one is the reason.
    for ([_]Verdict{ .flash_size, .chip, .option_bytes, .hardware_watchdog, .read_protection, .write_protection, .payload, .installed }) |expected| {
        try expectEqual(expected, try verdict());
        switch (expected) {
            .flash_size => board.regs.flash_kib = 32,
            .chip => board.regs.chip_id = 0x2036_0510,
            .option_bytes => board.regs.obr = 1 << 1,
            .hardware_watchdog => board.regs.obr = 1 << 2 | 1 << 1,
            .read_protection => board.regs.obr = 1 << 2,
            .write_protection => board.regs.wpr = 7,
            .payload => payload_crc = null,
            .installed => install(&payload),
            else => unreachable,
        }
    }
    try expectEqual(.equal, try verdict());
}

test "update_check: write protection bits other than 0, 1 and 2 are ignored" {
    update_init();
    board.regs.wpr = 7;
    try expectEqual(.go, try verdict());
}

test "a refused update erases only the updater's first page" {
    update_init();
    board.regs.wpr = ~@as(u32, 1 << 1);
    try expectEqual(.reset, run(u.UPDATE_START));
    try expect_operations(&.{.{ .erase = image_page }});
    try expectEqual(0, board.resumes);
    for (0..loader_pages) |page| try std.testing.expectEqualSlices(u32, loader_page(&old, page), &flash[page]);
}

test "the first pass writes the stub first, skips equal pages, and page 0 last" {
    update_init();
    var data = old;
    for ([_]usize{ 5, 6, 30 }) |page| data[page * page_words ..][0..page_words].* = loader_page(&payload, page).*;
    install(&data);
    board.resumes = 3;
    try expectEqual(.loader, try boot());
    try expect_new_loader();
    var buffer: [80]Operation = undefined;
    try expect_operations(update_operations(&buffer, true, &.{ 5, 6, 30 }));
    try expectEqual(true, board.guarded);
    try expectEqual(0, board.watchdog_starts);
    try expectEqual(0, board.resumes);
}

test "the supply is read before each operation outside the page-0 windows" {
    update_init();
    try expectEqual(.loader, try boot());
    var expected: std.ArrayList(usize) = .empty;
    defer expected.deinit(std.testing.allocator);
    try expected.append(std.testing.allocator, 0);
    for (2..64) |done| try expected.append(std.testing.allocator, done);
    try expected.appendSlice(std.testing.allocator, &.{ 64, 66 });
    try std.testing.expectEqualSlices(usize, expected.items, board.readings.items);
}

test "update_resume rewrites every page and counts the resume once it is about to write" {
    update_init();
    install(&payload);
    flash[0] = stub;
    board.resumes = 2;
    board.lsi = false;
    try expectEqual(.reset, run(u.UPDATE_RESUME));
    try expect_new_loader();
    var buffer: [80]Operation = undefined;
    try expect_operations(update_operations(&buffer, false, &.{}));
    try expectEqual(1, board.resume_setups);
    try expectEqual(1, board.watchdog_starts);
    try expectEqual(false, board.guarded);
    // Counted, then cleared by the finish.
    try expectEqual(0, board.resumes);
}

test "a resume that stops on a low supply before its first erase is not counted" {
    update_init();
    flash[0] = stub;
    board.resumes = 2;
    board.low = &.{0};
    try expectEqual(.stop, run(u.UPDATE_RESUME));
    try expect_operations(&.{});
    try expectEqual(2, board.resumes);
    // A low reading after the first write stops a resume that has been counted.
    board.low = &.{3};
    try expectEqual(.stop, run(u.UPDATE_RESUME));
    try expect_operations(&.{ .{ .erase = 1 }, .{ .program = 1 } });
    try expectEqual(3, board.resumes);
}

test "a low supply stops the update where it is read" {
    // Before the stub's first erase: nothing written.
    update_init();
    board.low = &.{0};
    try expectEqual(.stop, run(u.UPDATE_START));
    try expect_operations(&.{});
    // Before page 7's erase: the stub stays.
    update_init();
    board.low = &.{13};
    try expectEqual(.stop, run(u.UPDATE_START));
    try expectEqual(14, operations.items.len);
    try std.testing.expectEqualSlices(u32, &stub, &flash[0]);
    try expectEqual(0, board.resumes);
    try expectEqual(.loader, try boot());
    try expect_new_loader();
    try expectEqual(0, board.resumes);
}

test "a resume that finds seven counted resumes writes nothing and leaves the IWDG off" {
    update_init();
    flash[0] = stub;
    board.resumes = u.UPDATE_RESUME_LIMIT;
    try expectEqual(.limit, run(u.UPDATE_RESUME));
    try expect_operations(&.{});
    try expectEqual(0, board.watchdog_starts);
    try expectEqual(null, board.guarded);
    try expectEqual(u.UPDATE_RESUME_LIMIT, board.resumes);
}

test "update_resume without the stub refuses" {
    update_init();
    install(&payload);
    board.resumes = 4;
    try expectEqual(.reset, run(u.UPDATE_RESUME));
    try expect_operations(&.{.{ .erase = image_page }});
    try expectEqual(0, board.resumes);
    try expectEqual(0, board.watchdog_starts);
}

test "a page-0 window holds three attempts and no more" {
    for ([_]bool{ true, false }) |stub_window| {
        for ([_]u32{ 2, 3 }) |failures| {
            update_init();
            if (stub_window) {
                failing_programs[0] = failures;
            } else {
                install(&payload);
                flash[0] = stub;
                failing_programs[0] = failures;
            }
            const end = run(if (stub_window) u.UPDATE_START else u.UPDATE_RESUME);
            const before: usize = if (stub_window) 0 else 2 * (loader_pages - 1);
            const attempts: usize = @min(failures + 1, u.UPDATE_ATTEMPTS);
            if (operations.items.len < before + 2 * attempts + @intFromBool(failures < u.UPDATE_ATTEMPTS))
                return error.TooFewOperations;
            const window = operations.items[before..];
            for (0..attempts) |i| {
                try expectEqual(Operation{ .erase = 0 }, window[2 * i]);
                try expectEqual(Operation{ .program = 0 }, window[2 * i + 1]);
            }
            if (failures < u.UPDATE_ATTEMPTS) {
                try expect(end != .stop);
                try expect(!std.meta.eql(window[2 * attempts], Operation{ .erase = 0 }));
            } else {
                try expectEqual(.stop, end);
                try expectEqual(2 * attempts, window.len);
            }
        }
    }
}

test "a failed erase in a page-0 window skips that attempt's program" {
    update_init();
    failing_erases[0] = 1;
    try expectEqual(.loader, try boot());
    try expect_new_loader();
    try expectEqual(Operation{ .erase = 0 }, operations.items[0]);
    try expectEqual(Operation{ .erase = 0 }, operations.items[1]);
    try expectEqual(Operation{ .program = 0 }, operations.items[2]);
    try expectEqual(Operation{ .erase = 1 }, operations.items[3]);
}

test "a page of 1 to 31 gets one attempt, and its failure stops the run" {
    for ([_]bool{ true, false }) |erase| {
        update_init();
        if (erase) failing_erases[5] = 1 else failing_programs[5] = 1;
        try expectEqual(.stop, run(u.UPDATE_START));
        var buffer: [80]Operation = undefined;
        var list: std.ArrayList(Operation) = .initBuffer(&buffer);
        list.appendSliceAssumeCapacity(&.{ .{ .erase = 0 }, .{ .program = 0 } });
        page_operations(&list, 1, &.{});
        list.items.len = 2 + 2 * 4 + @as(usize, if (erase) 1 else 2);
        try expect_operations(list.items);
        try std.testing.expectEqualSlices(u32, &stub, &flash[0]);
    }
}

test "a cut after any operation ends in the new loader, but for the two page-0 erases" {
    update_init();
    try expectEqual(.loader, try boot());
    const count = operations.items.len;
    try expectEqual(2 + 2 * (loader_pages - 1) + 3, count);
    update_init();
    flash[0] = stub;
    _ = run(u.UPDATE_RESUME);
    const resume_count = operations.items.len;

    var boot0: std.ArrayList(usize) = .empty;
    defer boot0.deinit(std.testing.allocator);
    for (0..count + 1) |after| {
        update_init();
        board.cuts = &.{after};
        if (try boot() == .boot0) {
            try boot0.append(std.testing.allocator, after);
            for (flash[0]) |word| try expectEqual(policy.ERASED_WORD, word);
        } else try expect_new_loader();
    }
    try std.testing.expectEqualSlices(usize, &.{ 1, count - 2 }, boot0.items);

    // And a second cut anywhere in the resume that follows, while page 0 holds the stub.
    for (2..count - 2) |after| {
        boot0.clearRetainingCapacity();
        for (0..resume_count + 1) |second| {
            update_init();
            const cuts = [_]usize{ after, second };
            board.cuts = &cuts;
            if (try boot() == .boot0) {
                try boot0.append(std.testing.allocator, second);
            } else try expect_new_loader();
        }
        try std.testing.expectEqualSlices(usize, &.{resume_count - 2}, boot0.items);
    }
}

// flash.c on the host: register accesses go to a model of the controller and SysTick.

extern fn hosted_flash_erase(address: u32, start: u32, ticks: u32) bool;
extern fn hosted_flash_program(address: u32, data: *const Page, start: u32, ticks: u32) bool;
extern fn flash_wait_idle(kilopolls: u32) bool;
extern var flash_launched: bool;

const controller = struct {
    const statr = 0x4002_200c;
    const ctlr = 0x4002_2010;
    const stk_cntl = 0xe000_f008;
    const page_address = c.FLASH_BASE + 0x4000;

    var now: u64 = 0;
    /// An operation keeps the controller busy until bsy_until, with BSY set from visible_at:
    /// it may not show at once after STRT or PGSTRT (RM §32.5.6). EOP follows the end.
    var visible_at: u64 = 0;
    var bsy_until: u64 = 0;
    var wrbsy_until: u64 = 0;
    var eop_pending: bool = false;
    var flags: u32 = 0;
    /// How long each operation, and each word written to the program buffer, keeps the
    /// controller busy, and how long of that BSY does not show.
    var bsy_ticks: u64 = 0;
    var wrbsy_ticks: u64 = 0;
    var hidden_ticks: u64 = 0;
    var statr_reads: usize = 0;
    /// A write to a register or to the page while an operation still ran.
    var busy_write: bool = false;
    var control: u32 = 0x8080;
    var page: Page = undefined;
    var words_written: usize = 0;
    /// Writes to the controller's registers.
    var writes: usize = 0;
    var last_write: u64 = 0;

    fn init() void {
        now = 1000;
        visible_at = 0;
        bsy_until = 0;
        wrbsy_until = 0;
        eop_pending = false;
        flags = 0;
        bsy_ticks = 16_000;
        wrbsy_ticks = 0;
        hidden_ticks = 0;
        statr_reads = 0;
        busy_write = false;
        flash_launched = false;
        control = 0x8080;
        page = @splat(0);
        words_written = 0;
        writes = 0;
    }

    fn word(address: usize) *u32 {
        std.debug.assert(address >= page_address and address < page_address + c.PAGE_SIZE);
        return &page[(address - page_address) / 4];
    }
};

export fn io_read32(address: *volatile u32) u32 {
    const a = @intFromPtr(address);
    switch (a) {
        controller.stk_cntl => {
            controller.now += 50;
            return @truncate(controller.now);
        },
        controller.statr => {
            // Time passes while the loader waits without a deadline, too.
            controller.now += 10;
            controller.statr_reads += 1;
            if (controller.eop_pending and controller.now >= controller.bsy_until) {
                controller.flags |= eop;
                controller.eop_pending = false;
            }
            var value = controller.flags;
            if (controller.now >= controller.visible_at and controller.now < controller.bsy_until) value |= 1;
            if (controller.now < controller.wrbsy_until) value |= 2;
            return value;
        },
        controller.ctlr => return controller.control,
        else => return controller.word(a).*,
    }
}

export fn io_write32(address: *volatile u32, value: u32) void {
    const a = @intFromPtr(address);
    if (a >= controller.page_address and a < controller.page_address + c.PAGE_SIZE) {
        // The RM forbids this while BSY is set.
        if (controller.now < controller.bsy_until) controller.busy_write = true;
        controller.word(a).* = value;
        controller.words_written += 1;
        controller.wrbsy_until = controller.now + controller.wrbsy_ticks;
        return;
    }
    controller.writes += 1;
    controller.last_write = controller.now;
    if (controller.now < controller.bsy_until) controller.busy_write = true;
    if (a == controller.statr) controller.flags &= ~(value & eop);
    if (a == controller.ctlr) {
        controller.control = value & ~@as(u32, 1 << 6 | 1 << 21);
        if (value & (1 << 6) != 0) controller.page = @splat(policy.ERASED_WORD);
        if (value & (1 << 6 | 1 << 21) != 0) {
            controller.visible_at = controller.now + controller.hidden_ticks;
            controller.bsy_until = controller.visible_at + controller.bsy_ticks;
            controller.eop_pending = true;
        }
    }
}

export fn io_read16(address: *volatile u16) u16 {
    _ = address;
    return 0;
}

export fn io_write16(address: *volatile u16, value: u16) void {
    _ = address;
    _ = value;
}

const eop: u32 = 1 << 5;
const deadline = u.UPDATE_DEADLINE_TICKS;

test "flash.c: the deadline holds for the whole operation, counted from the feed" {
    controller.init();
    // No single WRBSY wait comes near the deadline, but all 64 together would pass it.
    controller.wrbsy_ticks = 300_000;
    const start: u32 = @truncate(controller.now);
    try expect(!hosted_flash_program(controller.page_address, &content(0, 1), start, deadline));
    const elapsed = controller.now - start;
    try expect(elapsed >= deadline and elapsed < deadline + 1000);
    try expectEqual(deadline / 300_000 + 1, controller.words_written);
}

test "flash.c: each attempt waits for BSY before it writes to the controller" {
    for ([_]bool{ true, false }) |clears| {
        controller.init();
        controller.bsy_ticks = std.math.maxInt(u64) / 2;
        const first: u32 = @truncate(controller.now);
        try expect(!hosted_flash_erase(controller.page_address, first, deadline));
        try expect(controller.now - first >= deadline);
        // The controller is still busy when the next attempt starts.
        const writes = controller.writes;
        const second: u32 = @truncate(controller.now);
        controller.bsy_until = if (clears) controller.now + 5_000_000 else std.math.maxInt(u64);
        controller.bsy_ticks = 16_000;
        const done = hosted_flash_erase(controller.page_address, second, deadline);
        try expectEqual(clears, done);
        if (clears) {
            try expect(controller.writes > writes);
            try expect(controller.last_write >= second + 5_000_000);
        } else {
            try expectEqual(writes, controller.writes);
            try expect(controller.now - second >= deadline and controller.now - second < deadline + 1000);
        }
    }
}

test "flash.c: an erase and a program without faults" {
    controller.init();
    try expect(hosted_flash_erase(controller.page_address, 0, 0));
    const data = content(3, 4);
    try expect(hosted_flash_program(controller.page_address, &data, 0, 0));
    try std.testing.expectEqualSlices(u32, &data, &controller.page);
    // Locked again.
    try expectEqual(0x8080, controller.control);
    try expect(!controller.busy_write);
}

test "flash.c: an operation whose BSY shows late still ends before the next write" {
    controller.init();
    controller.hidden_ticks = 5_000;
    try expect(hosted_flash_erase(controller.page_address, 0, 0));
    const data = content(5, 6);
    try expect(hosted_flash_program(controller.page_address, &data, 0, 0));
    try std.testing.expectEqualSlices(u32, &data, &controller.page);
    try expect(!controller.busy_write);
    try expect(!flash_launched);
    try expect(flash_wait_idle(1));
}

test "flash.c: the reset wait returns once BSY and WRBSY are clear" {
    for ([_]bool{ false, true }) |write_buffer| {
        controller.init();
        if (write_buffer) controller.wrbsy_until = controller.now + 5_000 else controller.bsy_until = controller.now + 5_000;
        const until = controller.now + 5_000;
        try expect(flash_wait_idle(u.FLASH_RESET_KILOPOLLS_UPDATER));
        try expect(controller.now >= until and controller.now < until + 20);
    }
    // Idle: one read.
    controller.init();
    try expect(flash_wait_idle(u.FLASH_RESET_KILOPOLLS_UPDATER));
    try expectEqual(1, controller.statr_reads);
}

test "flash.c: after a command that reached its deadline, the reset wait waits for its end" {
    for ([_]bool{ false, true }) |shows| {
        controller.init();
        // BSY shows only after the deadline, or shows and outlasts it.
        if (shows) controller.bsy_ticks = deadline * 2 else controller.hidden_ticks = deadline * 2;
        const start: u32 = @truncate(controller.now);
        try expect(!hosted_flash_erase(controller.page_address, start, deadline));
        try expect(flash_launched);
        try expect(controller.now < controller.bsy_until);
        try expect(flash_wait_idle(u.FLASH_RESET_KILOPOLLS_UPDATER));
        try expect(controller.now >= controller.bsy_until);
        try expect(!controller.busy_write);
    }
}

test "flash.c: the reset wait gives up after its bound" {
    controller.init();
    controller.bsy_until = std.math.maxInt(u64);
    try expect(!flash_wait_idle(3));
    try expectEqual(3 * 1024, controller.statr_reads);
    controller.init();
    controller.bsy_until = std.math.maxInt(u64);
    try expect(!flash_wait_idle(0));
    try expectEqual(0, controller.statr_reads);
}

test "the reset wait lasts at least ten flash budgets at each image's clock" {
    // Each poll takes at least 3 cycles: a load, a test and a branch.
    const budget_us: u64 = u.FLASH_BUDGET_MS * 1000;
    try expect(@as(u64, u.FLASH_RESET_KILOPOLLS_LOADER) * 1024 * 3 >= 10 * budget_us * 96);
    try expect(@as(u64, u.FLASH_RESET_KILOPOLLS_UPDATER) * 1024 * 3 >= 10 * budget_us * 8);
    // update_trap counts the updater's polls in one register.
    try expect(@as(u64, u.FLASH_RESET_KILOPOLLS_UPDATER) * 1024 <= std.math.maxInt(u32));
}
