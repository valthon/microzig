//! Check that linked ESP scheduler functions and BLE controller callbacks and tables, and USB logger sections, are
//! in RAM and reach flash only through the cold panic functions.
//!
//! The image is linked with `--emit-relocs`, so every address the linker resolved stays
//! recorded against the instruction or data word that uses it. From the roots the check
//! follows those relocations through the linked functions and data objects in RAM that they
//! reach, and fails on any that resolves into flash other than a call into a documented
//! exit or a literal argument formed immediately before a core heap panic. Other flash
//! addresses fail where the code first forms them, however they are later used. A `lui` with no relocation whose value, plus any
//! 12-bit offset, could reach flash (a numeric address) fails as well, as does a relocation
//! type the check does not know. The walk also checks literal pointers in initialized
//! RAM data and decodes direct branches and AUIPC pairs resolved by the assembler.
//! The threat model is code emitted by Zig/LLVM from in-bounds Zig and the pinned
//! controller blobs. The walk does not trace accesses past the object named by a
//! relocation, addresses built by shifts or arithmetic beyond LUI/AUIPC pairs,
//! packed unaligned literal pointers, fallthrough past a function's declared end,
//! or addresses supplied at runtime.
//! For C6 direct boot, also check that startup copies every initialized RAM section.
//! In --clock mode, check only that the shared extended clock sections are in
//! RAM and their call and data references stay there, except for the fatal exit.
//! In --esp154 mode, check the linked slot-29 handler and its TX launch closure,
//! and the launch of a submitted TX, which the time budget keeps in RAM,
//! with no exceptions for flash references. A notify callback is registered at
//! run time, outside the relocation graph: `notify` of a struct `WakeCallback`,
//! the name that the clients in this tree give it, is a root. An image without
//! one fails, so a renamed callback is not missed, and the driver refuses any
//! callback in flash when it is registered.
//! In --crypto mode, check the masked AES or SHA block, also without exceptions.
//! With --radio-fatal-only, check only the radio fail-stop and exhaustion
//! record roots, so a Debug image can show they hold without inlining.
//! Scan unrelated maskers only in USB logger modes. Use --verbose after the
//! mode flags to report allowlist entries that matched no mask in the image.
const std = @import("std");
const elf = std.elf;

const npl_slots = @import("ble_ram_layout.zig").npl_slots;

/// `abi.ExtFuncs` words for the RAM hooks. IDF v6.1.1 marks assert, random and
/// reset_modem IRAM_ATTR. MicroZig also keeps the allocator hooks resident.
const ext_ram_hooks = .{
    .{ 3, ".hook_malloc" },
    .{ 4, ".hook_free" },
    .{ 7, ".controller_assert" },
    .{ 8, ".random" },
    .{ 11, ".reset_modem" },
};
const ext_words = 13;
const ext_magic = 0xa5a5a5a5;
/// Global entry points the controller imports (bt/porting/mem/os_mempool.c MEMPOOL_IRAM_ATTR).
const mempool_roots = [_][]const u8{ "os_memblock_get", "os_memblock_put" };

const Section = struct { name: []const u8, addr: u32, size: u32, offset: u32, flash: bool, bits: bool, code: bool };
const Symbol = struct { name: []const u8, addr: u32, size: u32, function: bool = false, executable: bool = false };
const Relocation = struct { site: u32, target: u32, kind: u32, stack_end: bool };
const StartupCopy = struct {
    load_start: ?u32 = null,
    ram_start: ?u32 = null,
    ram_end: ?u32 = null,
};

/// RISC-V relocation types (psABI): the ones that point at what an instruction or data word
/// uses, and the ones that only annotate another relocation or the linker's own work.
const reference_kinds = [_]u32{
    1, // R_RISCV_32
    16, // R_RISCV_BRANCH
    17, // R_RISCV_JAL
    18, // R_RISCV_CALL
    19, // R_RISCV_CALL_PLT
    23, // R_RISCV_PCREL_HI20
    26, // R_RISCV_HI20
    27, // R_RISCV_LO12_I
    28, // R_RISCV_LO12_S
    44, // R_RISCV_RVC_BRANCH
    45, // R_RISCV_RVC_JUMP
};

const Image = struct {
    wifi_flash_start: u32 = 0,
    wifi_flash_end: u32 = 0,
    bytes: []const u8,
    header: elf.Header,
    sections: []const Section,
    /// Function and data symbols with a size, sorted by address; aliases share an address.
    symbols: []const Symbol,
    interrupt_stack_setup: ?u32,
    startup_copy: StartupCopy,
    rom_coex_adapter_pointer: ?u32,

    /// Relocations against allocated sections, sorted by site.
    relocations: []const Relocation,

    fn section_at(image: Image, addr: u32) ?Section {
        for (image.sections) |section|
            if (addr >= section.addr and addr - section.addr < section.size) return section;
        return null;
    }

    /// Any flash in [low, high].
    fn flash_within(image: Image, low: u32, high: u32) bool {
        if ((low < 0x3c80_0000 and high >= 0x3c00_0000) or
            (low < 0x4300_0000 and high >= 0x4200_0000)) return true;
        for (image.sections) |section| {
            if (!section.flash) continue;
            if (low <= section.addr + section.size - 1 and section.addr <= high) return true;
        }
        return false;
    }

    fn in_flash(image: Image, addr: u32) bool {
        return flash_address(addr) or if (image.section_at(addr)) |section| section.flash else false;
    }

    /// Every symbol that contains `addr`.
    fn symbols_at(image: Image, arena: std.mem.Allocator, addr: u32) ![]const Symbol {
        var out: std.ArrayList(Symbol) = .empty;
        const last = std.sort.upperBound(Symbol, image.symbols, addr, struct {
            fn order(key: u32, symbol: Symbol) std.math.Order {
                return std.math.order(key, symbol.addr);
            }
        }.order);
        var i = last;
        // Symbols and aliases may overlap. Keep all containing extents.
        while (i > 0) {
            i -= 1;
            const symbol = image.symbols[i];
            if (addr - symbol.addr < symbol.size) try out.append(arena, symbol);
        }
        return out.items;
    }

    fn named(image: Image, name: []const u8) ?Symbol {
        for (image.symbols) |symbol| if (symbol.function and std.mem.eql(u8, symbol.name, name)) return symbol;
        return null;
    }

    fn read(image: Image, addr: u32, len: usize) ?[]const u8 {
        const section = image.section_at(addr) orelse return null;
        if (!section.bits or addr - section.addr + len > section.size) return null;
        return image.bytes[section.offset + (addr - section.addr) ..][0..len];
    }

    fn word(image: Image, addr: u32) ?u32 {
        const raw = image.read(addr, 4) orelse return null;
        return std.mem.readInt(u32, raw[0..4], .little);
    }

    fn relocations_in(image: Image, start: u32, len: u32) []const Relocation {
        const order = struct {
            fn order(key: u32, relocation: Relocation) std.math.Order {
                return std.math.order(key, relocation.site);
            }
        }.order;
        const first = std.sort.lowerBound(Relocation, image.relocations, start, order);
        const last = std.sort.lowerBound(Relocation, image.relocations, start +% len, order);
        return image.relocations[first..@max(first, last)];
    }

    /// The end of the code or data that starts at `addr` and has no symbol of its own (a
    /// jump table or anonymous constant): the next symbol or the section's end.
    fn extent(image: Image, addr: u32) u32 {
        const section = image.section_at(addr) orelse return 0;
        var end = section.addr + section.size;
        for (image.symbols) |symbol| if (symbol.addr > addr and symbol.addr < end) {
            end = symbol.addr;
        };
        return end - addr;
    }
};

const WalkPolicy = enum { general, budgeted, esp154, foreground, paired_radio, c3_sleep };
const Mode = enum { scheduler, scheduler_and_ble, ble_only, clock, esp154, crypto, usj, usj_c3, usj_zero, usj_zero_c3, c3_sleep, radio_fatal_only };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.ExpectedElfPath;
    var options = args[2..];
    // The radio fail-stop roots combine with every mode but --c3-sleep, which
    // walks its own roots alone, so the flag may appear anywhere.
    // `--radio-fatal-only` checks those roots alone: a Debug image, where the
    // scheduler and the vendor-table roots still lean on ReleaseSmall inlining.
    var radio_fatal = false;
    var radio_fatal_only = false;
    for (options, 0..) |option, index| {
        radio_fatal_only = std.mem.eql(u8, option, "--radio-fatal-only");
        if (!radio_fatal_only and !std.mem.eql(u8, option, "--radio-fatal")) continue;
        radio_fatal = true;
        const rest = try arena.alloc([:0]const u8, options.len - 1);
        @memcpy(rest[0..index], options[0..index]);
        @memcpy(rest[index..], options[index + 1 ..]);
        options = rest;
        break;
    }
    var mode: Mode = if (radio_fatal_only) .radio_fatal_only else .scheduler;
    if (options.len != 0 and !radio_fatal_only) {
        if (std.mem.eql(u8, options[0], "--ble")) {
            mode = .scheduler_and_ble;
            options = options[1..];
        } else if (std.mem.eql(u8, options[0], "--ble-only")) {
            mode = .ble_only;
            options = options[1..];
        }
    }
    // The image allocates the BLE heap hooks from the shared radio heap.
    const shared_heap = options.len != 0 and std.mem.eql(u8, options[0], "--shared-heap");
    if (shared_heap) {
        if (mode != .scheduler_and_ble and mode != .ble_only) return error.ExpectedBleMode;
        options = options[1..];
    }
    if (options.len != 0 and std.mem.eql(u8, options[0], "--clock")) {
        mode = .clock;
        options = options[1..];
    }
    if (options.len != 0 and std.mem.eql(u8, options[0], "--esp154")) {
        mode = .esp154;
        options = options[1..];
    }
    if (options.len != 0 and std.mem.eql(u8, options[0], "--crypto")) {
        mode = .crypto;
        options = options[1..];
    }
    if (options.len != 0 and std.mem.eql(u8, options[0], "--usj")) {
        mode = .usj;
        options = options[1..];
        if (options.len != 0 and std.mem.eql(u8, options[0], "--usj-c3")) {
            mode = .usj_c3;
            options = options[1..];
        }
        if (options.len != 0 and std.mem.eql(u8, options[0], "--zero-hold")) {
            mode = if (mode == .usj_c3) .usj_zero_c3 else .usj_zero;
            options = options[1..];
        }
    }
    if (options.len != 0 and std.mem.eql(u8, options[0], "--c3-sleep")) {
        if (radio_fatal) return error.InvalidOptionCombination;
        mode = .c3_sleep;
        options = options[1..];
    }
    const direct_boot_copy = options.len != 0 and std.mem.eql(u8, options[0], "--direct-boot-copy");
    if (direct_boot_copy) {
        if (mode == .scheduler) return error.ExpectedBleMode;
        options = options[1..];
    }
    const wifi_table = options.len != 0 and std.mem.eql(u8, options[0], "--wifi-table");
    if (wifi_table) options = options[1..];
    const fault_trap = options.len != 0 and std.mem.eql(u8, options[0], "--fault-trap");
    if (fault_trap) options = options[1..];
    const verbose = options.len != 0 and std.mem.eql(u8, options[0], "--verbose");
    if (verbose) options = options[1..];
    if (options.len != 0 and (options.len < 2 or !std.mem.eql(u8, options[0], "--require")))
        return error.UnknownOption;
    if (mode == .ble_only and options.len != 0) {
        std.log.err("--require cannot be used with --ble-only", .{});
        return error.InvalidOptionCombination;
    }
    const required = if (options.len == 0) options else options[1..];
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(64 * 1024 * 1024));
    const failures = try check(arena, bytes, mode, shared_heap, direct_boot_copy, required, wifi_table, fault_trap, radio_fatal, verbose);
    if (failures != 0) {
        std.log.err("{s}: {d} RAM placement failures", .{ args[1], failures });
        return error.RamPlacementFailed;
    }
}

/// The number of placement failures in a linked image.
fn check(arena: std.mem.Allocator, bytes: []const u8, mode: Mode, shared_heap: bool, direct_boot_copy: bool, required: []const [:0]const u8, wifi_table: bool, fault_trap: bool, radio_fatal: bool, verbose: bool) !usize {
    const image = try load(arena, bytes);
    var failures: usize = 0;
    var roots: std.ArrayList(Symbol) = .empty;
    if (paired_image(image)) try check_paired_masks(arena, image);
    switch (mode) {
        .c3_sleep => {
            try check_c3_retention(image);
            for ([_][]const u8{ "hal.sleep_c3_deep.request", "hal.sleep_c3_deep.rtc_ticks_ram", "hal.sleep_c3_deep.Undo.restore", "hal.sleep_c3_deep.park_cpu" }) |name| {
                const symbol = image.named(name) orelse {
                    std.log.err("missing C3 RAM entry {s}", .{name});
                    failures += 1;
                    continue;
                };
                try add_root(arena, image, &roots, symbol, &failures);
            }
            if (image.named("hal.sleep_c3_deep.request_bench")) |symbol| {
                try add_root(arena, image, &roots, symbol, &failures);
            }
            return failures + try walk(arena, image, roots.items, .c3_sleep);
        },
        .scheduler => try add_scheduler_roots(arena, image, &roots, &failures),
        .scheduler_and_ble => {
            try add_scheduler_roots(arena, image, &roots, &failures);
            try add_ble_roots(arena, image, &roots, &failures, shared_heap);
        },
        .ble_only => try add_ble_roots(arena, image, &roots, &failures, shared_heap),
        .clock => failures += try add_clock_roots(arena, image, &roots),
        .esp154 => {
            const entry = image.named("hal.radio.ieee802154.portable.irq_entry") orelse return error.MissingEsp154Interrupt;
            try add_root(arena, image, &roots, entry, &failures);
            const launch = for (image.symbols) |symbol| {
                if (symbol.function and std.mem.eql(u8, function_name(symbol.name), "hal.radio.ieee802154.portable_core.State.start_tx")) break symbol;
            } else return error.MissingEsp154Launch;
            try add_root(arena, image, &roots, launch, &failures);
            failures += try check_radio_masks(arena, image, &roots, verbose);
        },
        .crypto => {
            for ([_][]const u8{ "hal.aes.transform", "hal.sha.compress" }) |name| {
                if (image.named(name)) |block| try add_root(arena, image, &roots, block, &failures);
            }
            if (roots.items.len == 0 and failures == 0) return error.MissingCryptoBlock;
        },
        .usj, .usj_c3, .usj_zero, .usj_zero_c3 => {
            try add_usj_roots(arena, image, &roots, &failures, mode);
            failures += try add_clock_roots(arena, image, &roots);
            failures += try check_budgeted_masks(arena, image, &roots, mode, verbose);
        },
        .radio_fatal_only => {},
    }
    if (mode != .radio_fatal_only) try add_radio_table_roots(arena, image, &roots, &failures, mode, wifi_table);
    if (radio_fatal) try add_radio_fatal_roots(arena, image, &roots, &failures);
    if (fault_trap) {
        const handler = image.named("coex_ieee802154.trap_handler") orelse return error.MissingFaultTrapHandler;
        try add_root(arena, image, &roots, handler, &failures);
    }
    if (direct_boot_copy) failures += try check_startup_copy(image);
    failures += check_required(image, required);
    const policy: WalkPolicy = switch (mode) {
        .clock, .usj, .usj_c3, .usj_zero, .usj_zero_c3 => .budgeted,
        .esp154, .crypto => .esp154,
        else => .general,
    };
    failures += try walk(arena, image, roots.items, policy);
    return failures;
}

fn check_c3_retention(image: Image) !void {
    const section = image.section_at(0x5000_0000) orelse return error.MissingC3RetainedSection;
    if (!std.mem.eql(u8, section.name, ".rtc.noinit") or section.bits or section.code or
        section.addr != 0x5000_0000 or section.size < 8 or section.size > 0x1f00)
        return error.InvalidC3RetainedSection;
    for (image.sections) |other| {
        if (other.addr < 0x5000_2000 and @as(u64, other.addr) + other.size > 0x5000_0000 and !std.mem.eql(u8, other.name, section.name))
            return error.OverlappingC3RetainedSection;
    }
    var reader = std.Io.Reader.fixed(image.bytes);
    const header = try elf.Header.read(&reader);
    var allocated = header.iterateSectionHeadersBuffer(image.bytes);
    while (try allocated.next()) |shdr| {
        if (shdr.sh_addr != section.addr or shdr.sh_size != section.size) continue;
        if (shdr.sh_type != elf.SHT_NOBITS or shdr.sh_flags & elf.SHF_WRITE == 0 or shdr.sh_addralign < 16)
            return error.InvalidC3RetainedSection;
        break;
    } else return error.MissingC3RetainedSection;
    var programs = header.iterateProgramHeadersBuffer(image.bytes);
    while (try programs.next()) |program| {
        if (program.type != .LOAD or program.filesz == 0) continue;
        for ([_]u64{ program.vaddr, program.paddr }) |addr| {
            if (addr < 0x5000_2000 and addr + program.filesz > 0x5000_0000)
                return error.C3RetainedSectionInFlashLoad;
        }
    }
}

fn check_startup_copy(image: Image) !usize {
    const mapped_start = image.startup_copy.load_start orelse return error.MissingStartupCopySource;
    const ram_start = image.startup_copy.ram_start orelse return error.MissingStartupCopyStart;
    const ram_end = image.startup_copy.ram_end orelse return error.MissingStartupCopyEnd;
    // ESP32-C6 TRM v1.2 §5.3.3.1 describes the flash address range.
    // Direct boot maps flash offset zero at the start of that range.
    const flash_base = 0x4200_0000;
    if (ram_end <= ram_start or mapped_start < flash_base or
        @as(u64, mapped_start) + (ram_end - ram_start) > 0x4300_0000)
        return error.InvalidStartupCopyRange;
    const load_start = mapped_start - flash_base;

    var failures: usize = 0;
    for ([_][]const u8{ ".ram.ble_heap.text", ".ram.ble_heap.rodata" }) |name| {
        for (image.sections) |section| {
            if (direct_boot_copy_section(section) and std.mem.eql(u8, name, section.name)) break;
        } else {
            std.log.err("missing initialized direct-boot RAM section {s}", .{name});
            failures += 1;
        }
    }
    for (image.sections) |section| {
        if (!direct_boot_copy_section(section)) continue;
        if (section.addr < ram_start or @as(u64, section.addr) + section.size > ram_end) {
            std.log.err("{s} is outside the direct-boot startup copy destination", .{section.name});
            failures += 1;
            continue;
        }
        const expected = @as(u64, load_start) + (section.addr - ram_start);
        const actual = try section_load_address(image, section);
        if (actual != expected) {
            std.log.err("{s} has direct-boot load address {?x}, expected 0x{x} from the startup copy", .{ section.name, actual, expected });
            failures += 1;
        }
    }
    return failures;
}

fn direct_boot_copy_section(section: Section) bool {
    // ESP32-C6 TRM v1.2 §3.3 lists the HP and LP SRAM ranges. Identify RAM by
    // VMA so a custom output section is checked even if no BLE root reaches it.
    const end = @as(u64, section.addr) + section.size;
    return section.bits and ((section.addr < 0x4088_0000 and end > 0x4080_0000) or
        (section.addr < 0x5000_4000 and end > 0x5000_0000));
}

fn section_load_address(image: Image, section: Section) !?u64 {
    var address: ?u64 = null;
    var it = image.header.iterateProgramHeadersBuffer(image.bytes);
    while (try it.next()) |segment| {
        if (segment.type != .LOAD or section.addr < segment.vaddr) continue;
        const offset = section.addr - segment.vaddr;
        if (offset + section.size > @min(segment.filesz, segment.memsz) or
            segment.offset + offset != section.offset) continue;
        const candidate = segment.paddr + offset;
        if (address != null and address.? != candidate) return error.AmbiguousSectionLoadAddress;
        address = candidate;
    }
    return address;
}

fn load(arena: std.mem.Allocator, bytes: []const u8) !Image {
    var reader = std.Io.Reader.fixed(bytes);
    const header = try elf.Header.read(&reader);
    if (header.is_64 or header.machine != .RISCV or header.endian != .little) return error.ExpectedRiscv32Elf;

    var headers: std.ArrayList(elf.Elf64_Shdr) = .empty;
    var it = header.iterateSectionHeadersBuffer(bytes);
    while (try it.next()) |shdr| try headers.append(arena, shdr);
    const shstr = headers.items[header.shstrndx];
    const section_names = bytes[@intCast(shstr.sh_offset)..][0..@intCast(shstr.sh_size)];

    var sections: std.ArrayList(Section) = .empty;
    var symbols: std.ArrayList(Symbol) = .empty;
    var interrupt_stack_setup: ?u32 = null;
    var wifi_flash_start: u32 = 0;
    var wifi_flash_end: u32 = 0;
    var startup_copy: StartupCopy = .{};
    var rom_coex_adapter_pointer: ?u32 = null;
    var names: []const u8 = &.{};
    var table: []const elf.Elf32.Sym = &.{};
    for (headers.items) |shdr| {
        if (shdr.sh_flags & elf.SHF_ALLOC != 0 and shdr.sh_size != 0) {
            const name = std.mem.sliceTo(section_names[shdr.sh_name..], 0);
            try sections.append(arena, .{
                .name = name,
                .addr = @intCast(shdr.sh_addr),
                .size = @intCast(shdr.sh_size),
                .offset = @intCast(shdr.sh_offset),
                .flash = std.mem.startsWith(u8, name, ".flash"),
                .bits = shdr.sh_type != elf.SHT_NOBITS,
                .code = shdr.sh_flags & elf.SHF_EXECINSTR != 0,
            });
        }
        if (shdr.sh_type != elf.SHT_SYMTAB) continue;
        const strings = headers.items[shdr.sh_link];
        names = bytes[@intCast(strings.sh_offset)..][0..@intCast(strings.sh_size)];
        table = try read_array(arena, elf.Elf32.Sym, bytes, shdr);
        for (table) |symbol| {
            if (symbol.shndx == elf.SHN_UNDEF) continue;
            const name = std.mem.sliceTo(names[symbol.name..], 0);
            if (std.mem.eql(u8, name, "__wifi_flash_start")) wifi_flash_start = symbol.value;
            if (std.mem.eql(u8, name, "__wifi_flash_end")) wifi_flash_end = symbol.value;
            if (std.mem.eql(u8, name, "esp_rtos_interrupt_stack_setup")) interrupt_stack_setup = symbol.value;
            if (std.mem.eql(u8, name, "microzig_data_load_start")) startup_copy.load_start = symbol.value;
            if (std.mem.eql(u8, name, "microzig_data_start")) startup_copy.ram_start = symbol.value;
            if (std.mem.eql(u8, name, "microzig_data_end")) startup_copy.ram_end = symbol.value;
            // C6 ROM ABI data, outside the linked SRAM sections.
            if (symbol.shndx == elf.SHN_ABS and symbol.value == 0x4087ffb4 and
                std.mem.eql(u8, name, "g_coa_funcs_p")) rom_coex_adapter_pointer = symbol.value;
            const function = symbol.info.type == .FUNC;
            const executable = symbol.shndx < headers.items.len and
                headers.items[symbol.shndx].sh_flags & elf.SHF_EXECINSTR != 0;
            const scheduler = std.mem.startsWith(u8, name, scheduler_prefix) and (function or executable);
            // The blob assembler leaves zero-sized labels on its jump tables.
            const data_label = symbol.size == 0 and symbol.info.type == .NOTYPE and
                std.mem.startsWith(u8, name, ".L") and !executable and symbol.shndx < headers.items.len and
                headers.items[symbol.shndx].sh_flags & elf.SHF_ALLOC != 0;
            if (!scheduler and !data_label and (symbol.size == 0 or (!function and symbol.info.type != .OBJECT))) continue;
            try symbols.append(arena, .{
                .name = name,
                .addr = symbol.value,
                .size = symbol.size,
                .function = function,
                .executable = executable,
            });
        }
    }
    if (symbols.items.len == 0) return error.MissingSymbols;

    var relocations: std.ArrayList(Relocation) = .empty;
    for (headers.items) |shdr| {
        if (shdr.sh_type != elf.SHT_RELA) continue;
        if (headers.items[shdr.sh_info].sh_flags & elf.SHF_ALLOC == 0) continue;
        for (try read_array(arena, elf.Elf32.Rela, bytes, shdr)) |rela| {
            const info: u32 = @bitCast(rela.info);
            const index = info >> 8;
            if (index >= table.len) return error.BadRelocation;
            const symbol = table[index];
            try relocations.append(arena, .{
                .site = rela.offset,
                .target = symbol.value +% @as(u32, @bitCast(rela.addend)),
                .kind = info & 0xff,
                .stack_end = symbol.info.type == .OBJECT and symbol.size != 0 and rela.addend == symbol.size and
                    std.mem.eql(u8, std.mem.sliceTo(names[symbol.name..], 0), "esp_riscv.interrupt_stack"),
            });
        }
    }
    if (relocations.items.len == 0) return error.MissingRelocations; // linked without --emit-relocs

    std.mem.sort(Symbol, symbols.items, {}, struct {
        fn less(_: void, a: Symbol, b: Symbol) bool {
            return a.addr < b.addr;
        }
    }.less);
    std.mem.sort(Relocation, relocations.items, {}, struct {
        fn less(_: void, a: Relocation, b: Relocation) bool {
            return a.site < b.site;
        }
    }.less);
    return .{
        .bytes = bytes,
        .header = header,
        .sections = sections.items,
        .symbols = symbols.items,
        .interrupt_stack_setup = interrupt_stack_setup,
        .startup_copy = startup_copy,
        .wifi_flash_start = wifi_flash_start,
        .wifi_flash_end = wifi_flash_end,
        .rom_coex_adapter_pointer = rom_coex_adapter_pointer,
        .relocations = relocations.items,
    };
}

fn read_array(arena: std.mem.Allocator, comptime T: type, bytes: []const u8, shdr: elf.Elf64_Shdr) ![]const T {
    const count: usize = @intCast(shdr.sh_size / @sizeOf(T));
    const out = try arena.alloc(T, count);
    var reader = std.Io.Reader.fixed(bytes[@intCast(shdr.sh_offset)..][0..@intCast(shdr.sh_size)]);
    for (out) |*item| item.* = try reader.takeStruct(T, .little);
    return out;
}

fn find_object(image: Image, comptime prefix: []const u8, comptime suffix: []const u8) !Symbol {
    return try find_optional_object(image, prefix, suffix) orelse {
        std.log.err("missing table {s}*{s}", .{ prefix, suffix });
        return error.MissingTable;
    };
}

fn find_optional_object(image: Image, comptime prefix: []const u8, comptime suffix: []const u8) !?Symbol {
    var found: ?Symbol = null;
    for (image.symbols) |object| {
        if (object.function) continue;
        if (!std.mem.startsWith(u8, object.name, prefix) or !std.mem.endsWith(u8, object.name, suffix)) continue;
        if (found != null) return error.DuplicateTable;
        found = object;
    }
    return found;
}

/// A function that starts at `addr` whose name, or one of its aliases', satisfies `predicate`.
fn starting_at(image: Image, addr: u32, predicate: anytype) ?Symbol {
    var i = std.sort.lowerBound(Symbol, image.symbols, addr, struct {
        fn order(key: u32, symbol: Symbol) std.math.Order {
            return std.math.order(key, symbol.addr);
        }
    }.order);
    while (i < image.symbols.len and image.symbols[i].addr == addr) : (i += 1) {
        if (image.symbols[i].function and image.symbols[i].size != 0 and predicate.matches(image.symbols[i].name)) return image.symbols[i];
    }
    return null;
}

const Name = struct {
    name: []const u8,
    fn matches(p: Name, name: []const u8) bool {
        return std.mem.eql(u8, name, p.name);
    }
};

const Suffix = struct {
    suffix: []const u8,
    fn matches(p: Suffix, name: []const u8) bool {
        return std.mem.startsWith(u8, name, "hal.radio.") and std.mem.endsWith(u8, name, p.suffix);
    }
};

const AnyFunction = struct {
    fn matches(_: AnyFunction, _: []const u8) bool {
        return true;
    }
};

const Exit = struct {
    budgeted: bool,
    paired: bool,

    fn matches(exit: Exit, name: []const u8) bool {
        if (exit.budgeted) return clock_panic(name);
        const base = function_name(name);
        if (exit.paired and (one_of(base, &.{"hal.rtos.fail"}) or
            std.mem.startsWith(u8, base, "hal.systimer.Unit.fail_snapshot"))) return false;
        return allowed_exit(name);
    }
};

fn add_radio_table_roots(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol), failures: *usize, mode: Mode, wifi_table: bool) !void {
    const paired = paired_image(image);
    if (paired) {
        _ = try find_object(image, "hal.radio.coex.adapter", "");
        if (mode != .scheduler) _ = try find_object(image, "hal.radio.bluetooth_coex.coex_funcs", "");
        try add_root(arena, image, roots, image.named("hal.radio.fatal.panic") orelse return error.MissingRadioFaultReporter, failures);
    }
    if (wifi_table) _ = try find_object(image, "g_wifi_osi_funcs", "");
    for (image.symbols) |table| {
        if (table.function) continue;
        if (std.mem.eql(u8, table.name, "g_wifi_osi_funcs")) {
            try require_ram_table(image, table);
            // ESP-IDF v6.1 Wi-Fi OS adapter v9: version, callbacks, magic.
            if (table.size < 8 or table.size % 4 != 0 or image.word(table.addr) != 9 or
                image.word(table.addr + table.size - 4) != 0xdeadbeaf)
                return error.UnexpectedWifiAdapterLayout;
            // Pinned wifi_log uses this slot to decide whether it can
            // enter the variadic logging path with the cache disabled.
            if (paired and (table.size <= 84 * 4 or image.word(table.addr + 84 * 4) != 0)) {
                std.log.err("paired Wi-Fi OS adapter slot 84 (_log_writev) must be null", .{});
                failures.* += 1;
            }
            if (paired) {
                inline for (.{
                    .{ 45, "hal.radio.osi.pair_esp_event_post" },
                    .{ 83, "hal.radio.osi.pair_log_write" },
                }) |guard| {
                    const slot, const name = guard;
                    const target = image.word(table.addr + slot * 4) orelse return error.UnreadableTable;
                    const symbol = starting_at(image, target, Name{ .name = name });
                    if (symbol) |entry| {
                        try add_root(arena, image, roots, entry, failures);
                    } else {
                        std.log.err("{s} slot {d} requires resident guard {s}, found 0x{x}", .{ table.name, slot, name, target });
                        failures.* += 1;
                    }
                }
            }
            // Resolve the installed addresses and walk every cache-off slot.
            try resolve_slots(arena, image, roots, failures, table, 1, table.size / 4 - 1, if (paired) &.{ 7, 10, 11, 12, 15, 16, 25, 26, 30, 40, 43, 56, 57, 60, 66, 86, 87, 88, 89, 90, 91, 92, 93, 100, 102, 103, 105, 106, 107, 108 } else &.{});
        } else if (std.mem.eql(u8, table.name, "hal.radio.coex.adapter")) {
            try require_ram_table(image, table);
            if (table.size != 20 * 4 or image.word(table.addr) != 2 or image.word(table.addr + 19 * 4) != 0xdeadbeaf)
                return error.UnexpectedCoexAdapterLayout;
            try resolve_slots(arena, image, roots, failures, table, 1, 19, if (paired) &.{ 1, 4, 5, 6, 7, 8, 11 } else &.{});
        } else if (std.mem.startsWith(u8, table.name, "hal.radio.") and
            (std.mem.endsWith(u8, table.name, ".coex_funcs") or std.mem.eql(u8, table.name, "hal.radio.coex.ble_status_funcs")))
        {
            try require_ram_table(image, table);
            if (table.size != 6 * 4 or image.word(table.addr) != 0xfadebead or image.word(table.addr + 4) != 0x10006)
                return error.UnexpectedBleCoexLayout;
            try resolve_slots(arena, image, roots, failures, table, 2, 6, if (paired) &.{ 4, 5 } else &.{});
        }
    }
}

fn resolve_slots(
    arena: std.mem.Allocator,
    image: Image,
    roots: *std.ArrayList(Symbol),
    failures: *usize,
    table: Symbol,
    first: u32,
    end: u32,
    ram_closure: []const u32,
) !void {
    for (first..end) |index| {
        const slot: u32 = @intCast(index);
        const target = image.word(table.addr + slot * 4) orelse return error.UnreadableTable;
        const walk_slot = std.mem.indexOfScalar(u32, ram_closure, slot) != null;
        if (target == 0 and !walk_slot) continue;
        if (!walk_slot and rom_address(target)) continue;
        const callback = starting_at(image, target, AnyFunction{}) orelse {
            std.log.err("{s} slot {d} is not a linked callback at 0x{x}", .{ table.name, slot, target });
            failures.* += 1;
            continue;
        };
        if (walk_slot and !is_ram_code(image, callback)) {
            std.log.err("{s} slot {d} callback {s} is outside RAM code at 0x{x}", .{ table.name, slot, callback.name, callback.addr });
            failures.* += 1;
        } else if (walk_slot) {
            try roots.append(arena, callback);
        }
    }
}

const allocator_vtable_size = 4 * 4;

/// A function or one of its comptime instances (`name__anon_N`, `name__func_N`).
fn instance_of(name: []const u8, base: []const u8) bool {
    return std.mem.eql(u8, function_name(name), base) or
        (std.mem.startsWith(u8, name, base) and std.mem.startsWith(u8, name[base.len..], "__"));
}

fn controller_fail(name: []const u8) bool {
    const prefix = "hal.radio.ble.controller.Core(";
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    const end = std.mem.find(u8, name, ").fail") orelse return false;
    return instance_of(name[end + 2 ..], "fail");
}

/// The radio fail-stop (docs/design/esp-radio.md, "Radio fail-stop"): every
/// named step, the runtime entry, the NPL and controller fail paths the RAM
/// hooks reach, and the slot stop of an image built with
/// `fail_stop_on_allocation_failure`, and the record's readers where the image
/// links them out of line. The walk then checks that their call graphs, the step
/// text and the record stay in RAM.
fn add_radio_fatal_roots(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol), failures: *usize) !void {
    var steps: usize = 0;
    for (image.symbols) |symbol| {
        if (!symbol.function) continue;
        if (instance_of(symbol.name, "hal.radio.fatal.stop")) {
            steps += 1;
        } else if (!instance_of(symbol.name, "hal.radio.fatal.panic") and
            !instance_of(symbol.name, "hal.radio.ble.npl.fail") and !controller_fail(symbol.name) and
            !instance_of(symbol.name, "hal.radio.heap_record.slot_failed_stop") and
            !instance_of(symbol.name, "hal.radio.heap_record.snapshot") and
            !instance_of(symbol.name, "hal.radio.heap_exhaustion") and
            !instance_of(symbol.name, "hal.radio.esp32_h2.heap_exhaustion")) continue;
        try add_root(arena, image, roots, symbol, failures);
    }
    if (steps == 0) {
        std.log.err("missing hal.radio.fatal.stop in a radio image", .{});
        return error.MissingRadioFailStop;
    }
    try add_heap_record_roots(arena, image, roots, failures);
}

/// The record writers' vtables and every entry they name (the shared heap's
/// and the recording allocator's, where the image links them), and the
/// exhaustion record itself, which the fail-stop reads with the flash cache
/// off.
fn add_heap_record_roots(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol), failures: *usize) !void {
    // Every radio image allocates through a record writer: the recording
    // allocator (single-radio callback route, and the BLE NPL in every image)
    // or the shared heap.
    const recording = try find_optional_object(image, "hal.radio.heap_record.Recording.vtable", "");
    const shared_heap = try find_optional_object(image, "hal.radio.tlsf.Tlsf.vtable", "");
    const ble = try find_optional_object(image, "hal.radio.ble.npl.funcs", "");
    if (recording == null and (shared_heap == null or ble != null)) {
        std.log.err("missing hal.radio.heap_record.Recording.vtable in a radio image", .{});
        return error.MissingRecordWriter;
    }
    for ([_]?Symbol{ recording, shared_heap }) |found| {
        if (found) |table| {
            try require_ram_table(image, table);
            if (table.size != allocator_vtable_size) return error.UnexpectedAllocatorVTableLayout;
            try roots.append(arena, table);
            for (0..4) |index| {
                const target = image.word(table.addr + @as(u32, @intCast(index)) * 4) orelse return error.UnreadableTable;
                const entry = starting_at(image, target, AnyFunction{}) orelse return error.MissingAllocatorCallback;
                try add_root(arena, image, roots, entry, failures);
            }
        }
    }
    const record = try find_optional_object(image, "esp_radio_heap_record", "") orelse {
        std.log.err("missing esp_radio_heap_record in a radio image", .{});
        return error.MissingHeapRecord;
    };
    const section = image.section_at(record.addr) orelse return error.UnknownRootSection;
    if (!ram_section(section) or section.code) {
        std.log.err("esp_radio_heap_record is outside RAM data at 0x{x}", .{record.addr});
        return error.UnknownRootSection;
    }
}

fn paired_image(image: Image) bool {
    for (image.sections) |section| {
        if (std.mem.eql(u8, section.name, ".ram.ieee802154.coex")) return true;
    }
    return false;
}

fn require_ram_table(image: Image, table: Symbol) !void {
    const section = image.section_at(table.addr) orelse return error.UnknownRootSection;
    if (!ram_section(section) or section.code or image.read(table.addr, table.size) == null) {
        std.log.err("vendor table {s} is outside readable RAM data at 0x{x}", .{ table.name, table.addr });
        return error.UnknownRootSection;
    }
}

fn add_ble_roots(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol), failures: *usize, shared_heap: bool) !void {
    const paired = paired_image(image);
    const npl = try find_object(image, "hal.radio.ble.npl.funcs", "");
    const pair = for (image.symbols) |symbol| {
        if (std.mem.eql(u8, symbol.name, "hal.radio.bluetooth_coex.ext_funcs")) break @as(?Symbol, symbol);
    } else null;
    const ext = pair orelse try find_object(image, "hal.radio.ble.controller.", ".ext_funcs");
    // Root every heap vtable the image links, each by its own name: the
    // shared radio heap's TLSF vtable, required where the build says the
    // image allocates from it, and the core allocator's, required otherwise
    // (single-radio BLE takes the caller's allocator).
    const tlsf_heap = try find_optional_object(image, "hal.radio.tlsf.", ".vtable");
    const core_heap = try find_optional_object(image, "allocator.vtable", "");
    if (shared_heap and tlsf_heap == null) {
        std.log.err("missing table hal.radio.tlsf.*.vtable in a shared-heap image", .{});
        return error.MissingTable;
    }
    if (!shared_heap and core_heap == null) {
        std.log.err("missing table allocator.vtable", .{});
        return error.MissingTable;
    }
    for ([_]Symbol{ npl, ext }) |table| try require_ram_table(image, table);

    if (npl.size != npl_slots.len * 4) return error.UnexpectedNplLayout;
    for (npl_slots, 0..) |maybe_slot, index| {
        const target = image.word(npl.addr + @as(u32, @intCast(index)) * 4) orelse return error.UnreadableTable;
        const slot = maybe_slot orelse {
            if (target != 0) return error.UnexpectedNplCallback;
            continue;
        };
        const name = try std.fmt.allocPrint(arena, "hal.radio.ble.npl.{s}", .{slot.name});
        const callback = starting_at(image, target, Name{ .name = name }) orelse {
            std.log.err("NPL slot {d} requires {s}, found address 0x{x}", .{ index, name, target });
            return error.MissingNplCallback;
        };
        if (slot.ram) try add_root(arena, image, roots, callback, failures);
    }

    if (ext.size != ext_words * 4 or image.word(ext.addr + (ext_words - 1) * 4) != ext_magic)
        return error.UnexpectedExtFuncsLayout;
    if (paired) {
        try resolve_slots(arena, image, roots, failures, ext, 1, ext_words - 1, &.{});
        // The registration site names itself independently of its callbacks.
        const has_retirement = image.named("esp154_hci_retirement") != null;
        inline for (.{ "receive", "drop" }) |route| {
            const event = image.named("esp154_hci_" ++ route ++ "_event");
            const acl = image.named("esp154_hci_" ++ route ++ "_acl");
            if (std.mem.eql(u8, route, "receive") or has_retirement or event != null or acl != null) {
                try add_root(arena, image, roots, event orelse return error.MissingHciCallback, failures);
                try add_root(arena, image, roots, acl orelse return error.MissingHciCallback, failures);
            }
        }
    }
    inline for (ext_ram_hooks) |hook| {
        const index, const stock_suffix = hook;
        const suffix = if (pair != null and index == 11) ".reset_pair_modem" else stock_suffix;
        const target = image.word(ext.addr + index * 4) orelse return error.UnreadableTable;
        try add_root(arena, image, roots, (starting_at(image, target, Suffix{ .suffix = suffix })) orelse
            return error.MissingExtCallback, failures);
    }

    for ([_]?Symbol{ tlsf_heap, core_heap }) |maybe_heap| {
        const heap = maybe_heap orelse continue;
        try require_ram_table(image, heap);
        // std.mem.Allocator.VTable has four pointer-sized entries on RV32.
        if (heap.size != allocator_vtable_size) return error.UnexpectedAllocatorVTableLayout;
        try roots.append(arena, heap);
        for (0..4) |index| {
            const target = image.word(heap.addr + @as(u32, @intCast(index)) * 4) orelse return error.UnreadableTable;
            const entry = starting_at(image, target, AnyFunction{}) orelse return error.MissingAllocatorCallback;
            try add_root(arena, image, roots, entry, failures);
        }
    }

    if (pair != null) {
        const startup_heap = try find_object(image, "hal.radio.ble.startup_memory.", ".startup_vtable");
        try require_ram_table(image, startup_heap);
        if (startup_heap.size != allocator_vtable_size) return error.UnexpectedAllocatorVTableLayout;
        try resolve_slots(arena, image, roots, failures, startup_heap, 0, 4, &.{ 0, 1, 2, 3 });
    }

    for (mempool_roots) |name| {
        const function = image.named(name) orelse {
            std.log.err("missing {s}", .{name});
            return error.MissingCallback;
        };
        try add_root(arena, image, roots, function, failures);
    }
}

const scheduler_prefix = "hal.rtos.";

fn scheduler_lifecycle(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, scheduler_prefix)) return false;
    const method = function_name(name[scheduler_prefix.len..]);
    return one_of(method, &.{
        "init",                         "init_scheduler",       "join",                         "detach_task",       "RTOS_State.detach_task",
        "free_exited_task",             "wait_and_free",        "change_priority",              "set_base_priority", "log_task_info",
        "Context.format",               "reserve_phy_priority", "require_application_priority", "spawn",             "begin_lifecycle_priority_floor",
        "end_lifecycle_priority_floor",
    });
}

fn add_scheduler_roots(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol), failures: *usize) !void {
    var found = false;
    const before = failures.*;
    for (image.symbols) |symbol| {
        if (!std.mem.startsWith(u8, symbol.name, scheduler_prefix)) continue;
        if (symbol.executable and !symbol.function) {
            std.log.err("scheduler code symbol {s} has no function type", .{symbol.name});
            failures.* += 1;
            continue;
        }
        if (!symbol.function) continue;
        if (symbol.size == 0) {
            std.log.err("scheduler function {s} has no function extent", .{symbol.name});
            failures.* += 1;
            continue;
        }
        if (scheduler_lifecycle(symbol.name) or allowed_exit(symbol.name)) continue;
        found = true;
        const section = image.section_at(symbol.addr);
        if (section == null or !ram_section(section.?) or !section.?.code or
            !one_of(section.?.name, &.{ ".ram.text", ".ram_text" }) or image.read(symbol.addr, symbol.size) == null)
        {
            std.log.err("scheduler function {s} is outside RAM text at 0x{x}", .{ symbol.name, symbol.addr });
            failures.* += 1;
            continue;
        }
        try roots.append(arena, symbol);
    }
    if (!found and failures.* == before) return error.MissingSchedulerRoots;
}

fn add_usj_roots(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol), failures: *usize, mode: Mode) !void {
    const service = [_][]const u8{
        "raw_poll_now",      "service_now",   "producer_claim", "producer_space", "producer_publish",
        "service_owed",      "request_raw",   "raw_status",     "release_raw",    "raw_granted",
        "sample_service",    "retire_shared", "line_progress",  "apply_raw",      "publish_service",
        "service_note_host", "publish_hold",  "pend",
    };
    const zero = [_][]const u8{
        "service_now",            "fold_call_reset", "call_note_host",          "recover_raw",
        "zero_boot_recover",      "zero_raw_packet", "commit_guarded",          "poll_guarded",
        "timeout_guarded",        "start_hold_zero", "mark_dropped",            "release",
        "call_raw_flush",         "try_claim",       "claim_log",               "drop_if_stalled",
        "confirm_guarded_report", "finish_log",      "sample_disconnect",       "prepare_zero",
        "drop_pads",              "attach_zero",     "restore_zero_interrupts", "call_raw_poll",
        "raw_poll_now",
    };
    const required: []const []const u8 = switch (mode) {
        .usj => &service,
        .usj_c3 => &(service ++ .{ "hold_applied", "reset_pads_service", "attach_service" }),
        .usj_zero => &zero,
        .usj_zero_c3 => &(zero ++ .{ "reset_pads_zero", "attach_pads_zero" }),
        else => unreachable,
    };
    for (required) |name| {
        var found = false;
        for (image.symbols) |symbol| {
            if (!symbol.function or symbol.size == 0) continue;
            const base = function_name(symbol.name);
            if (!std.mem.startsWith(u8, base, "hal.usb_serial_jtag.")) continue;
            const dot = std.mem.findScalarLast(u8, base, '.') orelse continue;
            if (!std.mem.eql(u8, base[dot + 1 ..], name)) continue;
            try add_root(arena, image, roots, symbol, failures);
            found = true;
        }
        if (!found) {
            std.log.err("missing USB logger section {s}", .{name});
            failures.* += 1;
        }
    }
}

fn add_clock_roots(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol)) !usize {
    var failures: usize = 0;
    for ([_][]const u8{
        "hal.systimer_read.State.extended_synthetic",
        "hal.systimer_read.State.extended_finish",
    }) |name| {
        var found = false;
        for (image.symbols) |symbol| {
            if (!symbol.function or !symbol.executable or symbol.size == 0) continue;
            if (!std.mem.eql(u8, function_name(symbol.name), name)) continue;
            found = true;
            try add_mask_root(arena, image, roots, symbol, &failures);
        }
        if (!found) {
            std.log.err("missing shared extended clock section {s}", .{name});
            failures += 1;
        }
    }
    return failures;
}

/// Scan every function so a mask inlined into an app or HAL caller still
/// needs a RAM entry. Walk the whole function from each budgeted masker,
/// including its direct callees, as a conservative check of the masked paths.
fn check_budgeted_masks(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol), mode: Mode, verbose: bool) !usize {
    var failures: usize = 0;
    const held = mode == .usj or mode == .usj_c3;
    var shared_used: [shared_maskers.len]bool = @splat(false);
    var held_used: [held_maskers.len]bool = @splat(false);
    var write_bit_used = false;
    for (image.symbols) |symbol| {
        if (!symbol.function or !symbol.executable or symbol.size == 0) continue;
        const code = image.read(symbol.addr, symbol.size) orelse return error.UnreadableFunction;
        if (!clears_mie(code)) continue;
        const name = function_name(symbol.name);
        if (record_match(name, &shared_maskers, &shared_used)) continue;
        if (std.mem.startsWith(u8, name, "hal.system.") and std.mem.endsWith(u8, name, ".write_bit")) {
            write_bit_used = true;
            continue;
        }
        if (held and std.mem.startsWith(u8, name, "hal.usb_serial_jtag.")) {
            const dot = std.mem.findScalarLast(u8, name, '.') orelse unreachable;
            if (record_match(name[dot + 1 ..], &held_maskers, &held_used)) continue;
        }
        try add_mask_root(arena, image, roots, symbol, &failures);
    }
    if (verbose) {
        for (shared_maskers, shared_used) |name, used| if (!used) report_unused(name);
        if (!write_bit_used) report_unused("hal.system.*.write_bit");
        if (held) for (held_maskers, held_used) |name, used| if (!used) report_unused(name);
    }
    return failures;
}

/// Check every relocation in each masking function and its transitive
/// callees, including addresses formed before the MIE clear.
/// Pointers passed in by callers outside this walk are not tracked.
fn check_paired_masks(arena: std.mem.Allocator, image: Image) !void {
    var strict: std.ArrayList(Symbol) = .empty;
    var foreground: std.ArrayList(Symbol) = .empty;
    var enhanced = false;
    var task = false;
    var launch = false;
    var adapter = false;
    var callback = false;
    var portable = false;
    for (image.sections) |section| {
        if (std.mem.eql(u8, section.name, ".ram.ieee802154.const")) portable = true;
    }
    for (image.symbols) |symbol| {
        if (symbol.function and std.mem.startsWith(u8, symbol.name, "hal.radio.ieee802154.portable_enhanced.")) enhanced = true;
    }
    for (image.symbols) |symbol| {
        if (!symbol.function) continue;
        const name = function_name(symbol.name);
        adapter = adapter or std.mem.startsWith(u8, name, "radio.Adapter.");
        callback = callback or client_callback(symbol.name);
        const radio = std.mem.startsWith(u8, name, "hal.radio.ieee802154");
        if (radio) {
            const code = image.read(symbol.addr, symbol.size) orelse return error.UnreadableFunction;
            if (clears_mie(code)) try foreground.append(arena, symbol);
        }
        const executor = std.mem.eql(u8, name, "hal.radio.ieee802154.portable_core.State.call_inner");
        if (executor) {
            task = true;
            try foreground.append(arena, symbol);
        }
        const tx = std.mem.eql(u8, name, "hal.radio.ieee802154.portable_core.State.start_tx");
        launch = launch or tx;
        if (client_callback(symbol.name) or (executor and enhanced) or tx)
            try strict.append(arena, symbol);
    }
    if (portable) {
        const entry = image.named("hal.radio.ieee802154.portable.irq_entry") orelse return error.MissingEsp154Interrupt;
        try strict.append(arena, entry);
        if (adapter and !callback) return error.MissingClientCallback;
        if (enhanced and !launch) return error.MissingEsp154Launch;
        if (!task) return error.MissingRadioExecutor;
        if (image.wifi_flash_start == 0 or image.wifi_flash_end < image.wifi_flash_start) return error.MissingWifiFlashBounds;
    }
    for (strict.items) |root| {
        if (!root.function or !is_ram_code(image, root)) return error.FlashRadioEntry;
    }
    if (try walk(arena, image, strict.items, .paired_radio) != 0) return error.RadioPlacementFailed;
    if (try walk(arena, image, foreground.items, .foreground) != 0) return error.RadioPlacementFailed;
}

/// Every section that the portable 802.15.4 driver masks beside a live
/// receiver is a root: a flash cache miss in one delays the service of an RX
/// END and the interrupts after an ACK (docs/design/esp-openthread.md
/// "What `E` rests on").
fn check_radio_masks(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol), verbose: bool) !usize {
    var failures: usize = 0;
    var masks = false;
    var callbacks = false;
    var used: [radio_maskers.len]bool = @splat(false);
    next: for (image.symbols) |symbol| {
        if (!symbol.function or !symbol.executable or symbol.size == 0) continue;
        const name = function_name(symbol.name);
        const callback = client_callback(symbol.name);
        if (callback) {
            callbacks = true;
        } else {
            if (!std.mem.startsWith(u8, name, "hal.radio.ieee802154")) continue;
            const code = image.read(symbol.addr, symbol.size) orelse return error.UnreadableFunction;
            if (!clears_mie(code)) continue;
        }
        for (radio_maskers, &used) |suffix, *matched| if (std.mem.endsWith(u8, name, suffix)) {
            matched.* = true;
            continue :next;
        };
        if (!callback) masks = true;
        if (!is_ram_code(image, symbol)) {
            std.log.err("{s} {s} flash", .{ symbol.name, if (callback) "is called under the driver's mask and is in" else "masks interrupts from" });
            failures += 1;
            continue;
        }
        try roots.append(arena, symbol);
    }
    if (verbose) for (radio_maskers, used) |name, matched| if (!matched) report_unused(name);
    if (!masks) {
        std.log.err("no section of the 802.15.4 driver that masks interrupts", .{});
        return error.MissingRadioMask;
    }
    if (!callbacks) {
        std.log.err("no client callback named WakeCallback.notify", .{});
        return error.MissingClientCallback;
    }
    return failures;
}

/// `notify` of a struct declared as `WakeCallback`. The clients choose that
/// struct with an `if`, so it is anonymous to Zig, which appends a
/// compilation-dependent index to its name.
fn client_callback(name: []const u8) bool {
    const owner = std.mem.cutSuffix(u8, function_name(name), ".notify") orelse return false;
    const dot = std.mem.findScalarLast(u8, owner, '.') orelse return false;
    const index = std.mem.cutPrefix(u8, owner[dot + 1 ..], "WakeCallback") orelse return false;
    if (index.len == 0) return true;
    return decimal(std.mem.cutPrefix(u8, index, "__struct_") orelse return false);
}

/// Sections that run with the receiver off.
const radio_maskers = [_][]const u8{
    // The start of the RF and the MAC, and their stop once the MAC is isolated.
    ".enable_checked",
    ".release_idle_rf",
    ".H2_Hardware.set_clocks",
    // The backoffs' seed, drawn ahead of the start.
    ".Backoffs.enable",
};

fn add_mask_root(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol), symbol: Symbol, failures: *usize) !void {
    if (!in_ram_text(image, symbol)) {
        std.log.err("{s} can clear mstatus.MIE outside RAM text", .{symbol.name});
        failures.* += 1;
        return;
    }
    try roots.append(arena, symbol);
}

fn record_match(name: []const u8, entries: []const []const u8, used: []bool) bool {
    for (entries, used) |entry, *matched| {
        if (!std.mem.eql(u8, name, entry)) continue;
        matched.* = true;
        return true;
    }
    return false;
}

fn report_unused(name: []const u8) void {
    // The logger images differ by chip and instrumentation.
    std.debug.print("unused interrupt mask allowlist entry: {s}\n", .{name});
}

const shared_maskers = [_][]const u8{
    // Boot, panic, trap return and interrupt setup.
    "esp_riscv.startup_logic._start_c",
    "esp_riscv.prepare_panic",
    "esp_riscv._handle_interrupt",
    "_handle_interrupt",
    "microzig.hang",
    "esp_riscv.init_interrupts",
    "esp_riscv.interrupt.disable",
    "esp_riscv.interrupt.enable",
    "esp_riscv.interrupt.set_type",
    "hal.usb_serial_jtag.init_interrupt",
    // Peripheral setup.
    "hal.rom.regi2c_write",
    "hal.rom.regi2c_write_mask",
    "hal.system.esp32_c6.enable_clocks_and_release_reset",
    // The self-test's own initialization and diagnostic masks.
    "selftest_usj_hold.init",
    "selftest_usj_hold.probe_adjacency",
    "selftest_usj_hold.measure_edge",
    "selftest_usj_hold.measure_masks",
    "selftest_usj_hold.mark_interrupt_stack",
    "selftest_usj_hold.snapshot_runs",
    "selftest_usj_hold.set_pads",
    "selftest_usj_hold.reset_delta",
    "selftest_usj_hold.snapshot_sites",
    "selftest_usj_hold.snapshot_irq_stats",
};

// Call-driven holding fallback, including C3 destructive re-enumeration.
const held_maskers = [_][]const u8{
    "fold_call_reset", "reset_pads_held",        "attach_held",              "call_note_host",     "reconnect_held",
    "call_raw_poll",   "recover_raw",            "recover_held_raw_at_boot", "commit_held_packet", "check_held_raw",
    "commit_guarded",  "poll_guarded",           "timeout_guarded",          "start_hold_held",    "reserve_call_driven",
    "end_call_driven", "count_dropped",          "mark_dropped",             "append_line",        "compact",
    "release",         "wait_for_hold_step",     "replay",                   "recover_timeout",    "call_raw_flush",
    "try_claim",       "lock_tx_held",           "unlock_tx_held",           "flush_held",         "claim_log",
    "drop_if_stalled", "confirm_guarded_report", "finish_log",               "check_radio_idle",
};

fn in_ram_text(image: Image, function: Symbol) bool {
    const section = image.section_at(function.addr) orelse return false;
    return section.code and ram_section(section) and one_of(section.name, &.{ ".ram.text", ".ram_text" });
}

fn clears_mie(code: []const u8) bool {
    var at: usize = 0;
    while (at + 2 <= code.len) {
        const half = std.mem.readInt(u16, code[at..][0..2], .little);
        if (half & 3 != 3) {
            at += 2;
            continue;
        }
        if (at + 4 > code.len) break;
        const word = std.mem.readInt(u32, code[at..][0..4], .little);
        at += 4;
        if (word & 0xfff0007f != 0x30000073) continue; // mstatus CSR
        const source = (word >> 15) & 31;
        const masks = switch ((word >> 12) & 7) {
            1 => true, // CSRRW can replace MIE with zero.
            3 => source != 0, // CSRRC with a register mask.
            5 => source & 8 == 0, // CSRRWI without MIE.
            7 => source & 8 != 0, // CSRRCI with MIE.
            else => false,
        };
        if (masks) return true;
    }
    return false;
}

fn check_required(image: Image, required: []const [:0]const u8) usize {
    var missing: usize = 0;
    for (required) |name| {
        for (image.symbols) |symbol| {
            if (symbol.function and symbol.size != 0 and symbol.executable and
                matches_required(function_name(symbol.name), name)) break;
        } else {
            std.log.err("missing required scheduler entry point {s}", .{name});
            missing += 1;
        }
    }
    return missing;
}

fn matches_required(actual: []const u8, expected: []const u8) bool {
    if (std.mem.eql(u8, actual, expected)) return true;
    // The selected ready queue and the trap vector are anonymous structs. Zig
    // appends a compilation-dependent index to their type names.
    const stem = std.mem.find(u8, actual, "__struct_") orelse return false;
    const suffix = actual[stem + "__struct_".len ..];
    const dot = std.mem.findScalar(u8, suffix, '.') orelse return false;
    if (!decimal(suffix[0..dot])) return false;
    return std.mem.startsWith(u8, expected, actual[0..stem]) and
        std.mem.eql(u8, expected[stem..], suffix[dot..]);
}

fn decimal(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn is_ram_code(image: Image, function: Symbol) bool {
    const section = image.section_at(function.addr) orelse return false;
    return ram_section(section) and section.code and image.read(function.addr, function.size) != null;
}

fn add_root(arena: std.mem.Allocator, image: Image, roots: *std.ArrayList(Symbol), function: Symbol, failures: *usize) !void {
    const section = image.section_at(function.addr);
    if (section == null or !ram_section(section.?) or !section.?.code or
        image.read(function.addr, function.size) == null)
    {
        std.log.err("callback {s} is outside RAM code at 0x{x}", .{ function.name, function.addr });
        failures.* += 1;
        return;
    }
    try roots.append(arena, function);
}

fn one_of(name: []const u8, comptime list: []const []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, name, entry)) return true;
    return false;
}

/// Zig suffixes specialized functions with a decimal index.
fn function_name(name: []const u8) []const u8 {
    const start = std.mem.find(u8, name, "__func_") orelse return name;
    if (!decimal(name[start + "__func_".len ..])) return name;
    return name[0..start];
}

/// A cold panic function is the only documented way out of RAM.
fn allowed_exit(name: []const u8) bool {
    const base = function_name(name);
    return one_of(base, &.{
        "hal.rtos.fail",
        "hal.clocks.esp32_h2_ble.fail_unpinned",
        "hal.lp_companion_hp.fail_lp_access",
    }) or (std.mem.startsWith(u8, base, "hal.radio.ble.controller.Core(") and
        std.mem.endsWith(u8, base, ").fail_assertion")) or
        clock_panic(name);
}

fn clock_panic(name: []const u8) bool {
    const base = function_name(name);
    return std.mem.startsWith(u8, base, "hal.systimer.Unit.fail_snapshot__struct_") and
        std.mem.endsWith(u8, base, ".fail");
}

// ESP image-boot memory regions in the port's build.zig. Check the address as
// well as the section name, so an orphan section in IROM cannot look resident.
fn flash_address(addr: u32) bool {
    return (addr >= 0x3c00_0000 and addr < 0x3c80_0000) or
        (addr >= 0x4200_0000 and addr < 0x4300_0000);
}

fn ram_section(section: Section) bool {
    const addr = section.addr;
    const end = @as(u64, addr) + section.size;
    const in_sram = (addr >= 0x4038_0000 and end <= 0x403c_e400) or
        (addr >= 0x3fc8_0000 and end <= 0x3fcc_e400) or
        (addr >= 0x4080_0000 and end <= 0x4086_e610);
    return in_sram and !section.flash and one_of(section.name, &.{
        ".ram.text.c3_sleep",   ".ram.text",                  ".ram_text",               ".ram.text.wifi",        ".data",                   ".data.wifi",         ".bss",
        ".ram.ieee802154.coex", ".ram.ieee802154.rtos_fault", ".ram.ieee802154.strings", ".ram.ieee802154.const", ".ram.ieee802154.helpers", ".ram.ble_heap.text", ".ram.ble_heap.rodata",
    });
}

fn rom_address(addr: u32) bool {
    // The ESP32-C3/C6/H2 ROM function ranges used by the port linker scripts.
    return addr >= 0x4000_0000 and addr < 0x4008_0000;
}

/// Permit only the scheduler vector's `la sp, interrupt_stack_end`. A load
/// through the same address still references whatever follows the stack.
fn vector_stack_setup(image: Image, item: Symbol, high: Relocation) bool {
    // A second reference to the end of the stack is an ordinary edge.
    const setup = image.interrupt_stack_setup orelse return false;
    if (!high.stack_end or high.kind != 23 or high.site != setup or
        !matches_required(item.name, "hal.rtos.interrupt_handler.handler_fn")) return false;
    const upper = image.word(high.site) orelse return false;
    const lower = image.word(high.site + 4) orelse return false;
    return upper & 0xfff == 0x117 and lower & 0xfffff == 0x10113; // auipc sp; addi sp, sp
}

const EdgeKind = enum { address, branch, call };

fn relocated_edge(kind: u32) EdgeKind {
    return switch (kind) {
        16, 17, 44, 45 => .branch, // BRANCH, JAL, RVC_BRANCH, RVC_JUMP
        18, 19 => .call, // CALL, CALL_PLT
        else => .address,
    };
}

fn one_of_kind(kind: u32, comptime list: []const u32) bool {
    return std.mem.findScalar(u32, list, kind) != null;
}

const CorePanic = struct {
    fn matches(_: CorePanic, name: []const u8) bool {
        return std.mem.startsWith(u8, name, "microzig.panic__struct_") and
            std.mem.endsWith(u8, name, ".panic_fn");
    }
};

/// Core uses @panic directly. Recognize the literal argument and direct call
/// together so a heap load, or any other call to flash, still fails the walk.
fn core_heap_panic(image: Image, item: Symbol, site: u32, target: u32, kind: EdgeKind) bool {
    const name = function_name(item.name);
    const message = if (std.mem.eql(u8, name, "allocator.do_free"))
        "free - address is not in range"
    else if (std.mem.eql(u8, name, "allocator.Chunk.unlink"))
        "unlink - Chunk is not free"
    else if (std.mem.eql(u8, name, "interrupt.CriticalSectionMutex.lock"))
        "mutex already locked"
    else
        return false;

    // Start at the literal's relocation. Require the two argument registers
    // to be set up immediately before the relocated call, with no intervening
    // instructions that could consume the flash pointer.
    for (image.relocations_in(item.addr, item.size)) |high| {
        if (high.kind != 26) continue; // R_RISCV_HI20
        const upper = image.word(high.site) orelse continue;
        const low_site = high.site + @sizeOf(u32);
        const lower = image.word(low_site) orelse continue;
        if (upper & 0xfff != 0x537 or lower & 0xfffff != 0x50513) continue;
        for (image.relocations_in(low_site, 1)) |low| {
            if (low.kind == 27 and low.target == high.target) break; // R_RISCV_LO12_I
        } else continue;
        if (!std.mem.eql(u8, image.read(high.target, message.len) orelse continue, message)) continue;

        const length_site = low_site + @sizeOf(u32);
        const length = image.read(length_site, 2) orelse continue;
        const half = std.mem.readInt(u16, length[0..2], .little);
        const width: u32 = if (half & 3 != 3) blk: {
            if (half != 0x4581 | (@as(u16, @intCast(message.len)) << 2)) continue; // c.li a1
            break :blk 2;
        } else blk: {
            if (image.word(length_site) != 0x593 | (@as(u32, @intCast(message.len)) << 20)) continue; // addi a1, zero
            break :blk 4;
        };
        const call_site = length_site + width;
        if (call_site >= item.addr + item.size) continue;
        for (image.relocations_in(call_site, 1)) |call| {
            if (relocated_edge(call.kind) != .call or starting_at(image, call.target, CorePanic{}) == null) continue;
            if (kind == .call and site == call.site and target == call.target) return true;
            if (kind == .address and (site == high.site or site == low_site) and target == high.target) return true;
        }
    }
    return false;
}

// The entry and the ISR side of these dispatchers are resident. The
// C6 and H2 blobs post events from their tasks and skip variadic logging cache-off.
fn is_task_branch(caller: []const u8, targets: []const Symbol) bool {
    for (targets) |target| {
        const name = function_name(target.name);
        if (std.mem.eql(u8, caller, "hal.radio.osi.pair_queue_send") and
            std.mem.eql(u8, name, "hal.radio.osi.queue_send")) return true;
        if (std.mem.eql(u8, caller, "hal.radio.osi.pair_esp_event_post") and
            std.mem.eql(u8, name, "hal.radio.osi.esp_event_post")) return true;
        if (std.mem.eql(u8, caller, "hal.radio.osi.pair_log_write") and
            std.mem.eql(u8, name, "hal.radio.osi.syslog")) return true;
        if (std.mem.startsWith(u8, name, "hal.radio.coex.SemaphoreCallbacks(") and
            ((std.mem.eql(u8, caller, "hal.radio.coex.PairSemaphoreSlots.take") and std.mem.endsWith(u8, name, ").take")) or
                (one_of(caller, &.{ "hal.radio.coex.PairSemaphoreSlots.give", "hal.radio.coex.pair_wifi_semphr_give" }) and
                    std.mem.endsWith(u8, name, ").give")))) return true;
    }
    return false;
}

/// Follow both relocated and assembler-resolved edges under the same rules.
fn follow(arena: std.mem.Allocator, image: Image, queue: *std.ArrayList(Symbol), item: Symbol, site: u32, target: u32, kind: EdgeKind, policy: WalkPolicy) !usize {
    if (policy == .foreground) {
        // The common start can block on a mutex, so it is only for callers
        // with interrupts enabled. The critical sections before it have ended.
        if (kind == .call) if (image.named("hal.radio.init")) |start| if (target == start.addr) return 0;
        // The linker script's proof of its layout is a value, not an address.
        if (kind == .address and target == 1 and std.mem.eql(u8, function_name(item.name), "hal.radio.ieee802154.portable.Radio.init")) return 0;
        const moved_string = if (image.section_at(target)) |section|
            std.mem.eql(u8, section.name, ".flash.vendor_strings")
        else
            false;
        if ((target >= image.wifi_flash_start and target < image.wifi_flash_end) or moved_string) {
            std.log.err("{s} at 0x{x} reaches moved Wi-Fi code or strings at 0x{x}", .{ item.name, site, target });
            return 1;
        }
    }
    // Both PTI setters supply valid priorities (esp-ieee802154-coex.md).
    // Only the pinned invalid-priority call is dead, never a data reference.
    if (policy == .paired_radio and kind == .call and site == item.addr + 0x24 and
        std.mem.eql(u8, item.name, "coex_ieee802154_pti_get") and
        // addi a4,a0,-1; li a5,3; bgeu a5,a4,+42 (skip the diagnostic).
        image.word(item.addr + 4) == 0xfff50713 and image.word(item.addr + 8) == 0xf563478d and
        image.word(item.addr + 10) == 0x02e7f563)
    {
        if (image.named("coexist_printf")) |log| if (target == log.addr) return 0;
    }
    if (policy != .foreground and image.in_flash(target)) {
        if (policy == .paired_radio) {
            if (!@import("builtin").is_test) std.debug.print("{s} at 0x{x} references flash 0x{x}\n", .{ item.name, site, target });
            return error.MaskedFlashReference;
        }
        // Core heap corruption still fails closed through a CPU exception
        // and reset with cache off. Exempt only the verified panic edge.
        if (policy == .general and core_heap_panic(image, item, site, target, kind)) return 0;
        if (policy != .esp154 and policy != .c3_sleep and kind == .call and starting_at(image, target, Exit{ .budgeted = policy == .budgeted, .paired = paired_image(image) }) != null) {
            if (image.section_at(target)) |section| {
                if (section.code) return 0;
            }
        }
        const what = try image.symbols_at(arena, target);
        if (policy != .esp154 and policy != .c3_sleep and kind != .address and is_task_branch(item.name, what)) return 0;
        std.log.err("{s} at 0x{x} references flash 0x{x} ({s})", .{
            item.name, site, target, if (what.len != 0) what[0].name else "data",
        });
        return 1;
    }
    const section = image.section_at(target) orelse {
        if (policy == .c3_sleep) {
            if (target >= 0x4000_0000 and target < 0x4006_0000) return 0;
        } else if (rom_address(target) or (kind == .address and target == image.rom_coex_adapter_pointer)) return 0;
        std.log.err("{s} at 0x{x} references unknown address 0x{x}", .{ item.name, site, target });
        return 1;
    };
    if (policy == .c3_sleep and kind == .address and std.mem.eql(u8, section.name, ".rtc.noinit")) return 0;
    if (!ram_section(section) and !(policy == .foreground and section.flash)) {
        std.log.err("{s} at 0x{x} references unknown section {s}", .{ item.name, site, section.name });
        return 1;
    }
    const containing = try image.symbols_at(arena, target);
    if (kind != .address or ((item.function or policy == .foreground) and section.code)) {
        const n = queue.items.len;
        for (containing) |symbol| {
            if (symbol.function and section.code) try queue.append(arena, symbol);
        }
        if (queue.items.len != n) return 0;
        std.log.err("{s} at 0x{x} targets 0x{x} without a containing executable function", .{ item.name, site, target });
        return 1;
    }
    if (containing.len == 0) {
        try queue.append(arena, .{ .name = item.name, .addr = target, .size = image.extent(target) });
    } else {
        for (containing) |symbol| {
            // LLVM's aggregate alias spans unrelated globals. The sized
            // field symbol names the storage actually addressed by this edge.
            if (containing.len > 1 and std.mem.startsWith(u8, symbol.name, ".L_MergedGlobals")) continue;
            try queue.append(arena, symbol);
        }
    }

    return 0;
}

fn walk(arena: std.mem.Allocator, image: Image, roots: []const Symbol, policy: WalkPolicy) !usize {
    var failures: usize = 0;
    // Aliases can differ in extent or symbol type. An earlier visit of a
    // shorter alias must not hide relocations in the rest of the object.
    var seen: std.AutoHashMapUnmanaged(struct { u32, u32, bool }, void) = .empty;
    var queue: std.ArrayList(Symbol) = .empty;
    try queue.appendSlice(arena, roots);
    while (queue.pop()) |item| {
        if ((try seen.getOrPut(arena, .{ item.addr, item.size, item.function })).found_existing) continue;
        if (item.function and (!(image.section_at(item.addr) orelse return error.UnknownRootSection).code or
            image.read(item.addr, item.size) == null))
        {
            std.log.err("reachable function {s} lacks readable executable bytes", .{item.name});
            failures += 1;
            continue;
        }
        for (image.relocations_in(item.addr, item.size)) |relocation| {
            const reference = switch (relocation.kind) {
                24, 25 => blk: { // R_RISCV_PCREL_LO12_I/S
                    for (image.relocations_in(relocation.target, 1)) |high| {
                        if (high.kind == 23) break :blk high;
                    }
                    std.log.err("{s} at 0x{x} has an unpaired PC-relative relocation", .{ item.name, relocation.site });
                    failures += 1;
                    continue;
                },
                43, 51 => continue, // R_RISCV_ALIGN, R_RISCV_RELAX
                else => relocation,
            };
            if (!one_of_kind(reference.kind, &reference_kinds)) {
                std.log.err("{s}: relocation type {d} at 0x{x} is not one the check knows", .{ item.name, relocation.kind, relocation.site });
                failures += 1;
                continue;
            }
            if (policy != .c3_sleep and (relocation.site == reference.site or
                (relocation.kind == 24 and relocation.site == reference.site + 4)) and
                vector_stack_setup(image, item, reference)) continue;
            failures += try follow(arena, image, &queue, item, relocation.site, reference.target, relocated_edge(reference.kind), policy);
        }
        failures += if (item.function) numeric_flash_addresses(image, item) else try literal_pointers(arena, image, &queue, item, policy);
        for (try same_section_targets(arena, image, item, policy == .budgeted or policy == .c3_sleep)) |edge| {
            failures += try follow(arena, image, &queue, item, edge.site, edge.target, edge.kind, policy);
        }
    }
    return failures;
}

fn sext(value: u32, comptime bits: u5) u32 {
    const shift: u5 = 32 - @as(u6, bits);
    return @bitCast(@as(i32, @bitCast(value << shift)) >> shift);
}

/// Calls and address loads the assembler resolved inside one section, which leave no
/// relocation: `jal`, `c.j`, `c.jal`, and `auipc` followed by `jalr`, `addi` or a load on the
/// same register. Functions placed together in `.ram_text` call each other this way.
const Edge = struct { site: u32, target: u32, kind: EdgeKind };
const Low = struct { offset: u32, kind: EdgeKind = .address };

/// Decode the instruction that supplies the low part of an unrelocated AUIPC.
fn pc_relative_low(code: []const u8, rd: u32) ?Low {
    if (code.len < 2) return null;
    const half: u32 = std.mem.readInt(u16, code[0..2], .little);
    switch (half & 3) {
        0 => {
            const op = half >> 13;
            if ((op == 2 or op == 6) and ((half >> 7) & 7) + 8 == rd) // c.lw or c.sw
                return .{ .offset = ((half >> 10) & 7) << 3 | ((half >> 6) & 1) << 2 | ((half >> 5) & 1) << 6 };
        },
        1 => if (half >> 13 == 0 and (half >> 7) & 31 == rd) { // c.addi
            return .{ .offset = sext(((half >> 12) & 1) << 5 | ((half >> 2) & 31), 6) };
        },
        2 => {
            if (half & 0xe07f == 0x8002 and (half >> 7) & 31 == rd) return .{ .offset = 0, .kind = .branch }; // c.jr or c.jalr
            if (rd == 2 and half >> 13 == 2) // c.lwsp
                return .{ .offset = ((half >> 12) & 1) << 5 | ((half >> 4) & 7) << 2 | ((half >> 2) & 3) << 6 };
            if (rd == 2 and half >> 13 == 6) // c.swsp
                return .{ .offset = ((half >> 9) & 0xf) << 2 | ((half >> 7) & 3) << 6 };
        },
        3 => {
            if (code.len < 4) return null;
            const word = std.mem.readInt(u32, code[0..4], .little);
            if ((word >> 15) & 31 != rd) return null;
            const opcode = word & 0x7f;
            if (opcode == 0x67) return .{ .offset = sext(word >> 20, 12), .kind = .branch };
            if (opcode == 0x03 or (opcode == 0x13 and (word >> 12) & 7 == 0))
                return .{ .offset = sext(word >> 20, 12) };
            if (opcode == 0x23) return .{ .offset = sext((word >> 25) << 5 | ((word >> 7) & 31), 12) };
        },
        else => unreachable,
    }
    return null;
}

fn same_section_targets(arena: std.mem.Allocator, image: Image, item: Symbol, budgeted: bool) ![]const Edge {
    const section = image.section_at(item.addr) orelse return &.{};
    if (!item.function or !section.code) return &.{};
    const code = image.read(item.addr, item.size) orelse return &.{};
    var targets: std.ArrayList(Edge) = .empty;
    var at: u32 = 0;
    var direct_jump_at: ?u32 = null;
    while (at + 2 <= code.len) {
        const pc = item.addr + at;
        const relocated = has_address_relocation(image, pc);
        const half: u32 = std.mem.readInt(u16, code[at..][0..2], .little);
        if (half & 3 != 3) {
            if (budgeted and half & 0xe07f == 0x8002 and
                (half >> 7) & 31 != 0 and half != 0x8082 and direct_jump_at != pc and !relocated)
            {
                std.log.err("{s} at 0x{x} has an unresolved compressed indirect jump", .{ item.name, pc });
                return error.UnresolvedIndirectJump;
            }
            const funct3 = half >> 13;
            if (!relocated and half & 3 == 1 and (funct3 == 1 or funct3 == 5)) {
                const imm = ((half >> 12) & 1) << 11 | ((half >> 11) & 1) << 4 | ((half >> 9) & 3) << 8 |
                    ((half >> 8) & 1) << 10 | ((half >> 7) & 1) << 6 | ((half >> 6) & 1) << 7 |
                    ((half >> 3) & 7) << 1 | ((half >> 2) & 1) << 5;
                try targets.append(arena, .{ .site = pc, .target = pc +% sext(imm, 12), .kind = .branch });
            } else if (!relocated and half & 3 == 1 and (funct3 == 6 or funct3 == 7)) {
                const imm = ((half >> 12) & 1) << 8 | ((half >> 10) & 3) << 3 |
                    ((half >> 5) & 3) << 6 | ((half >> 3) & 3) << 1 | ((half >> 2) & 1) << 5;
                try targets.append(arena, .{ .site = pc, .target = pc +% sext(imm, 9), .kind = .branch });
            }
            at += 2;
            continue;
        }
        if (at + 4 > code.len) break;
        const insn = std.mem.readInt(u32, code[at..][0..4], .little);
        if (budgeted and insn & 0x707f == 0x67 and insn != 0x8067 and direct_jump_at != pc and !relocated) {
            std.log.err("{s} at 0x{x} has an unresolved indirect jump", .{ item.name, pc });
            return error.UnresolvedIndirectJump;
        }
        if (relocated) {
            for (image.relocations_in(pc, 1)) |relocation| {
                if (relocated_edge(relocation.kind) == .call) direct_jump_at = pc + 4;
            }
            at += 4;
            continue;
        }
        if (insn & 0x7f == 0x6f) {
            const imm = (insn >> 31) << 20 | ((insn >> 21) & 0x3ff) << 1 | ((insn >> 20) & 1) << 11 | ((insn >> 12) & 0xff) << 12;
            try targets.append(arena, .{ .site = pc, .target = pc +% sext(imm, 21), .kind = .branch });
        } else if (insn & 0x7f == 0x63) {
            const imm = (insn >> 31) << 12 | ((insn >> 25) & 0x3f) << 5 |
                ((insn >> 8) & 0xf) << 1 | ((insn >> 7) & 1) << 11;
            try targets.append(arena, .{ .site = pc, .target = pc +% sext(imm, 13), .kind = .branch });
        } else if (insn & 0x7f == 0x17) {
            const rd = (insn >> 7) & 31;
            if (rd != 0) {
                const low = pc_relative_low(code[at + 4 ..], rd) orelse {
                    std.log.err("{s} at 0x{x} has an unresolved AUIPC", .{ item.name, pc });
                    return error.UnresolvedPcRelativeAddress;
                };
                if (low.kind == .branch) direct_jump_at = pc + 4;
                try targets.append(arena, .{ .site = pc, .target = pc +% (insn & 0xfffff000) +% low.offset, .kind = low.kind });
            }
        }
        at += 4;
    }
    return targets.items;
}

/// A `lui` that loads the upper bits of a flash address without a relocation: an address
/// written as a number, which the relocation walk cannot see.
fn numeric_flash_addresses(image: Image, item: Symbol) usize {
    const section = image.section_at(item.addr) orelse return 0;
    if (!item.function or !section.code or section.flash) return 0;
    const code = image.read(item.addr, item.size) orelse return 0;
    var failures: usize = 0;
    var at: u32 = 0;
    while (at + 2 <= code.len) {
        if (code[at] & 3 != 3) {
            at += 2;
            continue;
        }
        if (at + 4 > code.len) break;
        const insn = std.mem.readInt(u32, code[at..][0..4], .little);
        // The signed 12-bit offset of the `addi`, load, store or `jalr` that completes the
        // address reaches 2 KiB either side of the `lui` value.
        const upper = insn & 0xfffff000;
        if (insn & 0x7f == 0x37 and image.flash_within(upper -% 0x800, upper +% 0x7ff) and
            !has_address_relocation(image, item.addr + at))
        {
            std.log.err("{s} at 0x{x} forms an address within 2 KiB of flash from 0x{x} as a number", .{ item.name, item.addr + at, upper });
            failures += 1;
        }
        at += 4;
    }
    return failures;
}

/// A pointer written as an integer in initialized data carries no relocation. One into flash
/// fails; one to the start or the inside of any linked symbol is followed like a relocated
/// pointer, and the walk's visited set stops a symbol from being walked twice.
fn literal_pointers(arena: std.mem.Allocator, image: Image, queue: *std.ArrayList(Symbol), item: Symbol, policy: WalkPolicy) !usize {
    const bytes = image.read(item.addr, item.size) orelse return 0;
    // The Zig compiler emits fault messages as anonymous sentinel strings.
    // Text such as "io B" can otherwise decode as an aligned flash pointer.
    if (std.mem.startsWith(u8, item.name, "__anon_") and bytes.len > 8 and bytes[bytes.len - 1] == 0) {
        for (bytes[0 .. bytes.len - 1]) |byte| {
            if (!std.ascii.isPrint(byte)) break;
        } else return 0;
    }
    var failures: usize = 0;
    var offset = (4 - item.addr % 4) % 4;
    while (offset + 4 <= bytes.len) : (offset += 4) {
        const site = item.addr + offset;
        const target = std.mem.readInt(u32, bytes[offset..][0..4], .little);
        if (has_address_relocation(image, site)) continue;
        if (policy == .foreground) {
            if (image.section_at(target) == null) continue;
            failures += try follow(arena, image, queue, item, site, target, .address, policy);
        } else if (image.in_flash(target)) {
            std.log.err("{s} at 0x{x} contains literal flash pointer 0x{x}", .{ item.name, site, target });
            failures += 1;
        } else if ((try image.symbols_at(arena, target)).len != 0) {
            // A number inside another linked symbol, at its start or within it, is followed
            // like a relocated pointer to that address.
            failures += try follow(arena, image, queue, item, site, target, .address, policy);
        }
    }
    return failures;
}

fn has_address_relocation(image: Image, site: u32) bool {
    for (image.relocations_in(site, 1)) |relocation| {
        if (one_of_kind(relocation.kind, &reference_kinds) or relocation.kind == 24 or relocation.kind == 25)
            return true;
    }
    return false;
}

test "installed hook address must resolve to executable RAM" {
    const target = 0x4080_0000;
    var sections = [_]Section{.{ .name = ".ram.text", .addr = target, .size = 4, .offset = 0, .flash = false, .bits = true, .code = true }};
    var callbacks = [_]Symbol{.{ .name = "example_hook", .addr = target, .size = 4, .function = true, .executable = true }};
    const image: Image = .{
        .bytes = &.{ 0, 0, 0, 0 },
        .header = undefined,
        .sections = &sections,
        .symbols = &callbacks,
        .interrupt_stack_setup = null,
        .startup_copy = .{},
        .rom_coex_adapter_pointer = null,
        .relocations = &.{},
    };
    try std.testing.expect(is_ram_code(image, starting_at(image, target, AnyFunction{}).?));
    sections[0].name = ".flash.text";
    sections[0].addr = 0x4200_0020;
    sections[0].flash = true;
    callbacks[0].addr = sections[0].addr;
    try std.testing.expect(!is_ram_code(image, starting_at(image, sections[0].addr, AnyFunction{}).?));
}

test "a client callback is found in a named and in an anonymous struct" {
    for ([_][]const u8{
        "probe.WakeCallback.notify",
        "radio.Adapter.WakeCallback__struct_2041.notify",
        "owner.Owner.WakeCallback__struct_7.notify__func_12",
    }) |name| try std.testing.expect(client_callback(name));
    for ([_][]const u8{
        "radio.Adapter.WakeCallback__struct_2041.signal",
        "radio.Adapter.WakeCallback__struct_x.notify",
        "radio.Adapter.WakeCallbacks.notify",
        "radio.Adapter.notify",
        "notify",
    }) |name| try std.testing.expect(!client_callback(name));
}

test "paired masked closure rejects both a flash format and a Wi-Fi sleep call" {
    const root: Symbol = .{ .name = "masked", .addr = 0x40800000, .size = 4, .function = true, .executable = true };
    const flash = 0x42000120;
    for ([_]u32{ 26, 18 }) |kind| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const image: Image = .{
            .bytes = &.{ 0x13, 0, 0, 0 },
            .header = undefined,
            .sections = &.{
                .{ .name = ".ram.text", .addr = root.addr, .size = 4, .offset = 0, .flash = false, .bits = true, .code = true },
                .{ .name = if (kind == 26) ".flash.vendor_strings" else ".flash.text", .addr = flash, .size = 4, .offset = 0, .flash = true, .bits = true, .code = kind == 18 },
            },
            .symbols = &.{root},
            .interrupt_stack_setup = null,
            .startup_copy = .{},
            .rom_coex_adapter_pointer = null,
            .relocations = &.{.{ .site = root.addr, .target = flash, .kind = kind, .stack_end = false }},
        };
        try std.testing.expectError(error.MaskedFlashReference, walk(arena.allocator(), image, &.{root}, .paired_radio));
    }
}
