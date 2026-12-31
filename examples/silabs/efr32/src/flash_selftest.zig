const std = @import("std");
const mz = @import("microzig");
const frame = @import("selftest.zig");
const storage = @import("storage_selftest.zig");
const flash = mz.hal.flash;
const Flash = flash.KvFlash;
const page = flash.physical_page_size;

pub const panic = mz.panic;
pub const microzig_options: mz.Options = .{ .hal = .{ .claims = &.{flash.resources()} } };

comptime {
    mz.export_startup();
}

fn crc(start: usize, end: usize) u32 {
    var hash = std.hash.Crc32.init();
    var address = start;
    while (address < end) : (address += 4) {
        const word = storage.word(address);
        hash.update(std.mem.asBytes(&word));
    }
    return hash.final();
}

fn exercise(results: *frame.Results) !void {
    const scratch = try Flash.init(storage.scratch, page, storage.budgets);
    const base = storage.physical_base() + storage.scratch;
    const image = crc(flash.main_start, flash.image_end());
    const previous = crc(base - page, base);
    const following = crc(base + page, base + 2 * page);

    scratch.erase(0) catch |err| {
        results.check("initial scratch erase", false, "{s}", .{@errorName(err)});
        return;
    };
    results.check("initial scratch erase", true, "page", .{});

    const pattern = [_]u32{ 0x5555_5555, 0xaaaa_aaaa, 0x0f0f_0f0f, 0xf0f0_f0f0 };
    scratch.write(0, std.mem.asBytes(&pattern)) catch |err| {
        results.check("alternating word program", false, "{s}", .{@errorName(err)});
        return;
    };
    var programmed = true;
    var upper_erased = true;
    for (pattern, 0..) |word, index| {
        programmed = programmed and storage.word(base + 8 * index) == word;
        upper_erased = upper_erased and storage.word(base + 8 * index + 4) == 0xffff_ffff;
    }
    results.check("alternating word program", programmed, "mapped words", .{});
    results.check("upper halves", upper_erased, "erased", .{});

    // The second of the two programs that a double-word allows (RM §6.3.12).
    const again = if (scratch.write(0, std.mem.asBytes(&pattern[2]))) |_| true else |_| false;
    const combined = storage.word(base) == pattern[0] & pattern[2] and storage.word(base + 4) == 0xffff_ffff;
    results.check("program over a programmed word", again and combined, "only clears bits", .{});
    const zero: [4]u8 = @splat(0);
    const outside = if (scratch.write(Flash.erase_size, &zero)) |_| false else |err| err == error.OutOfRegion;
    results.check("out-of-region program rejected", outside and crc(base + page, base + 2 * page) == following, "target preserved", .{});

    const erased = if (scratch.erase(0)) |_| true else |_| false;
    var blank = erased;
    for (0..page / 4) |index| {
        if (storage.word(base + 4 * index) != 0xffff_ffff) blank = false;
    }
    results.check("dirty page erase", blank, "full physical page", .{});
    results.check("image sentinel", crc(flash.main_start, flash.image_end()) == image, "CRC", .{});
    results.check("preceding page sentinel", crc(base - page, base) == previous, "CRC", .{});
    results.check("following page sentinel", crc(base + page, base + 2 * page) == following, "CRC", .{});
}

pub fn main() void {
    frame.reopen_console();
    var results: frame.Results = .{};
    exercise(&results) catch |err| results.check("scratch setup", false, "{s}", .{@errorName(err)});
    results.repeat("flash_selftest");
}
