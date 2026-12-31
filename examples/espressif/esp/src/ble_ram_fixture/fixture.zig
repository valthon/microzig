//! A linked image with the shape the BLE RAM check reads: the NPL and ExtFuncs tables, their
//! callbacks and the os_mempool entry points. `fixture_options.case` picks a clean image or
//! one that reaches flash in a particular way, so the check is tested on real links.
const std = @import("std");
const options = @import("fixture_options");
const npl_slots = @import("ble_ram_layout").npl_slots;

const Callback = *const fn () callconv(.c) void;

/// Flash below 0x42001000 only, so a `lui` of 0x42001000 alone points past every flash
/// section and only its negative offset reaches flash.
const flash_page: [0x900]u8 linksection(".flash.rodata.page") = @splat(0);
/// Stands in for constants the compiler would leave in flash.
const flash_bytes: [4]u8 linksection(".flash.rodata.fixture") = .{ 1, 2, 3, 4 };
/// Stands in for a RAM helper's data: a pointer into flash.
var flash_pointer: *const volatile u8 linksection(".dram1.fixture_pointer") = &flash_bytes[1];

var sink: u8 = 0;
var selector: u32 = 0;
var unknown: *const volatile u8 = &sink;

noinline fn read_through(pointer: *const volatile u8) linksection(".ram_text") u8 {
    return pointer.*;
}

noinline fn tail_read(ignored: *const volatile u8) linksection(".ram_text") u8 {
    _ = ignored;
    return @call(.always_tail, read_through, .{&flash_bytes[2]});
}

noinline fn in_flash() callconv(.c) u8 {
    return @as(*volatile u8, &sink).*;
}

noinline fn helper() linksection(".ram_text") void {
    switch (comptime options.case) {
        else => sink = read_through(unknown),
        .branch_join => {
            var pointer = unknown;
            if (@as(*volatile u32, &selector).* != 0) pointer = &flash_bytes[0];
            sink = pointer.*;
        },
        .tail_call_argument => sink = tail_read(unknown),
        .stack_spill => {
            var slot: *const volatile u8 = &flash_bytes[3];
            const spilled: *volatile *const volatile u8 = &slot;
            sink = read_through(unknown);
            sink +%= spilled.*.*;
        },
        .data_pointer => sink = @as(*volatile *const volatile u8, &flash_pointer).*.*,
        .flash_call => sink = in_flash(),
        .numeric_address => sink = asm volatile (
            \\lui %[out], 0x42001
            \\lbu %[out], -0x800(%[out])
            : [out] "=r" (-> u8),
        ),
    }
}

fn eventq_put() linksection(".ram_text") callconv(.c) void {
    helper();
}
fn eventq_init() callconv(.c) void {}
fn hook_malloc() linksection(".ram_text") callconv(.c) void {}
fn hook_free() linksection(".ram_text") callconv(.c) void {}
fn heap_alloc() linksection(".ram_text") callconv(.c) void {
    if (options.case == .heap_flash_call) sink = in_flash();
}
const heap_vtable: [4]Callback linksection(".dram1.fixture_heap") = .{
    &heap_alloc, &hook_free, &hook_free, &hook_free,
};

fn assert_hook() linksection(".ram_text") callconv(.c) void {}
fn random_hook() linksection(".ram_text") callconv(.c) void {}
fn reset_modem_hook() linksection(".ram_text") callconv(.c) void {}
fn memblock_get() linksection(".ram_text") callconv(.c) void {}
fn memblock_put() linksection(".ram_text") callconv(.c) void {}

const wifi_fixture = options.case == .wifi_arbitration_flash or options.case == .wifi_table_flash;
const arbitration_slots = .{ 100, 102, 103, 105, 106 };

const Word = extern union { word: u32, callback: Callback };
const wifi_osi: [110]Word linksection(if (options.case == .wifi_table_flash) ".flash.rodata.fixture_wifi" else ".dram1.fixture_wifi") = table: {
    var entries: [110]Word = @splat(.{ .callback = event_ram });
    entries[0] = .{ .word = 9 };
    entries[84] = .{ .word = 0 };
    entries[109] = .{ .word = 0xdeadbeaf };
    for (arbitration_slots) |slot| entries[slot] = .{ .callback = arbitration(slot) };
    break :table entries;
};
const coex_osi: [20]Word linksection(".dram1.fixture_coex") = table: {
    var entries: [20]Word = @splat(.{ .callback = event_ram });
    entries[0] = .{ .word = 2 };
    entries[19] = .{ .word = 0xdeadbeaf };
    break :table entries;
};
const ble_scheme: [6]Word linksection(".dram1.fixture_scheme") = .{
    .{ .word = 0xfadebead },    .{ .word = 0x10006 },       .{ .word = 0 }, .{ .word = 0 },
    .{ .callback = event_ram }, .{ .callback = event_ram },
};

fn arbitration(comptime slot: u8) Callback {
    return &struct {
        fn run() linksection(".ram_text") callconv(.c) void {
            sink = in_flash() +% slot;
        }
    }.run;
}

const vendor_string: [2]u8 linksection(".vendor_string") = .{ 'x', 0 };
const paired_constant: u8 linksection(".paired_constant") = 1;

noinline fn pm_on_beacon_rx() linksection(".wifislpiram.1") void {
    @as(*volatile u8, &sink).* = 1;
}

noinline fn flash_helper() void {
    sink = read_through(&vendor_string[0]);
}

// No IRQ edge to this operation. Only the MIE clear identifies it.
fn independent_operation() linksection(".ram_text") callconv(.c) void {
    if (options.case == .preloaded_vendor_string) {
        // The register input forces address construction before the mask.
        asm volatile (
            \\csrci mstatus, 8
            \\lbu zero, 0(%[ptr])
            \\csrsi mstatus, 8
            :
            : [ptr] "r" (&vendor_string),
            : .{ .memory = true });
        return;
    }
    asm volatile ("csrci mstatus, 8" ::: .{ .memory = true });
    if (options.case == .masked_sleep_call) pm_on_beacon_rx() else flash_helper();
    asm volatile ("csrsi mstatus, 8" ::: .{ .memory = true });
}

comptime {
    if (options.case == .preloaded_vendor_string or options.case == .masked_sleep_call or options.case == .masked_vendor_string or options.case == .missing_radio_irq or options.case == .missing_wifi_bounds) {
        @export(&fault_reporter, .{ .name = "hal.radio.fatal.panic" });
        @export(&paired_constant, .{ .name = "paired_constant" });
        if (options.case != .missing_radio_irq) {
            @export(&event_ram, .{ .name = "hal.radio.ieee802154.portable.irq_entry" });
            @export(&event_ram, .{ .name = "hal.radio.ieee802154.portable_core.State.call_inner" });
            @export(&independent_operation, .{ .name = "hal.radio.ieee802154.portable.Radio.independent_operation" });
        }
        if (options.case == .missing_wifi_bounds) @export(&paired_constant, .{ .name = "missing_wifi_bounds" });
    }
}

fn fault_reporter() linksection(".ram.ieee802154.coex") callconv(.c) void {}

fn discard_event() linksection(".ram_text") callconv(.c) void {
    sink = in_flash();
}

fn discard_acl() linksection(".ram_text") callconv(.c) void {
    sink = in_flash() +% 1;
}

var installed_hci: [2]Callback = undefined;

fn register_retirement() linksection(".ram_text") callconv(.c) void {
    @as(*volatile [2]Callback, &installed_hci).* = .{ discard_event, discard_acl };
}

comptime {
    if (wifi_fixture or options.case == .missing_hci_drop_aliases) {
        @export(&fault_reporter, .{ .name = "hal.radio.fatal.panic" });
        @export(&coex_osi, .{ .name = "hal.radio.coex.adapter" });
    }
    if (wifi_fixture) {
        @export(&event_ram, .{ .name = "hal.rtos.is_initialized" });
        @export(&event_ram, .{ .name = "hal.radio.osi.pair_esp_event_post" });
        @export(&event_ram, .{ .name = "hal.radio.osi.pair_log_write" });
        @export(&wifi_osi, .{ .name = "g_wifi_osi_funcs" });
    }
    if (options.case == .missing_hci_drop_aliases) {
        @export(&ble_scheme, .{ .name = "hal.radio.bluetooth_coex.coex_funcs" });
        @export(&event_ram, .{ .name = "esp154_hci_receive_event" });
        @export(&event_ram, .{ .name = "esp154_hci_receive_acl" });
        @export(&register_retirement, .{ .name = "esp154_hci_retirement" });
    }
}

fn event_ram() linksection(".ram_text") callconv(.c) void {}
const npl_funcs: [npl_slots.len]?Callback linksection(".dram1.fixture_npl") = table: {
    var table: [npl_slots.len]?Callback = @splat(null);
    for (npl_slots, 0..) |maybe_slot, i| {
        const slot = maybe_slot orelse continue;
        table[i] = if (std.mem.eql(u8, slot.name, "eventq_put"))
            if (options.case == .missing_npl_callback) null else &eventq_put
        else if (slot.ram) &event_ram else &eventq_init;
    }
    break :table table;
};

const ExtFuncs = extern struct {
    version: u32 = 0x20250825,
    intr: [2]?*const anyopaque = @splat(null),
    malloc: Callback = &hook_malloc,
    free: Callback = &hook_free,
    task: [2]?*const anyopaque = @splat(null),
    assert: Callback = &assert_hook,
    random: Callback = &random_hook,
    ecc: [2]?*const anyopaque = @splat(null),
    reset_modem: ?Callback = if (options.case == .missing_ext_callback) null else &reset_modem_hook,
    magic: u32 = 0xa5a5a5a5,
};
const ext_funcs: ExtFuncs linksection(".dram1.fixture_ext") = .{};

noinline fn lifecycle() callconv(.c) void {
    sink = @as(*volatile u8, &sink).*;
}
fn scheduler_ram() linksection(".ram_text") callconv(.c) void {
    lifecycle();
}

// The next object contains a relocated pointer. The load names the preceding
// object plus its size, so the checker must follow the resolved address.
comptime {
    asm (
        \\.pushsection .dram1.adjacent,"aw",@progbits
        \\.balign 4
        \\.type fixture_before,@object
        \\fixture_before: .word 0
        \\.size fixture_before, 4
        \\.type fixture_after,@object
        \\fixture_after: .word fixture_flash_page
        \\.size fixture_after, 4
        \\.type plain_pointer,@object
        \\plain_pointer: .word fixture_flash_page
        \\.size plain_pointer, 4
        \\.popsection
        \\.pushsection .unexpected,"a",@progbits
        \\unexpected: .word 0
        \\.popsection
        \\.pushsection .orphan_irom,"a",@progbits
        \\orphan_irom: .word 0
        \\.popsection
        \\.set outside_image, 0x50000000
    );
    if (options.case == .literal_flash_pointer) asm (
        \\.pushsection .dram1.literal_pointer,"aw",@progbits
        \\.balign 4
        \\.type literal_pointer,@object
        \\literal_pointer: .word 0x42000000
        \\.size literal_pointer, 4
        \\.popsection
    );
    if (options.case == .literal_ram_chain) asm (
        \\.pushsection .dram1.literal_chain_a,"aw",@progbits
        \\.balign 4
        \\.type literal_chain_a,@object
        \\literal_chain_a: .word 0x4080f000
        \\.size literal_chain_a, 4
        \\.popsection
        \\.pushsection .literal_chain,"aw",@progbits
        \\.balign 4
        \\.type literal_chain_b,@object
        \\literal_chain_b: .word 0x42000000
        \\.size literal_chain_b, 4
        \\.popsection
    );
    if (options.case == .literal_ram_interior) asm (
        \\.pushsection .dram1.literal_chain_a,"aw",@progbits
        \\.balign 4
        \\.type literal_chain_a,@object
        \\literal_chain_a: .word 0x4080f004
        \\.size literal_chain_a, 4
        \\.popsection
        \\.pushsection .literal_chain,"aw",@progbits
        \\.balign 4
        \\.type literal_chain_b,@object
        \\literal_chain_b: .word 0, 0x42000000
        \\.size literal_chain_b, 8
        \\.popsection
    );
    if (options.case == .stack_end_load or options.case == .wrong_stack_site) asm (
        \\.pushsection .dram1.stack_fixture,"aw",@progbits
        \\.balign 4
        \\.type esp_riscv.interrupt_stack,@object
        \\esp_riscv.interrupt_stack: .word 0
        \\.size esp_riscv.interrupt_stack, 4
        \\.type stack_neighbor,@object
        \\stack_neighbor: .word fixture_flash_page
        \\.size stack_neighbor, 4
        \\.popsection
    );
    if (options.case == .non_code_function) asm (
        \\.pushsection .dram1.function_fixture,"aw",@progbits
        \\.balign 4
        \\.type data_function,@function
        \\data_function: .word 0x00008067
        \\.size data_function, 4
        \\.popsection
    );
    if (options.case == .executable_object_jump) asm (
        \\.pushsection .ram_text,"ax",@progbits
        \\.type hal.rtos.jump_to_object,@function
        \\hal.rtos.jump_to_object:
        \\j executable_object
        \\.size hal.rtos.jump_to_object, .-hal.rtos.jump_to_object
        \\.type executable_object,@object
        \\executable_object:
        \\lui a0, 0x42000
        \\lw a0, 0x200(a0)
        \\ret
        \\.size executable_object, .-executable_object
        \\.popsection
    );
    if (options.case == .untyped_scheduler) asm (
        \\.pushsection .ram_text,"ax",@progbits
        \\hal.rtos.untyped:
        \\la a0, fixture_flash_page
        \\ret
        \\.size hal.rtos.untyped, .-hal.rtos.untyped
        \\.popsection
    );
    if (options.case == .zero_sized_root) asm (
        \\.pushsection .ram_text,"ax",@progbits
        \\.type hal.rtos.unbounded,@function
        \\hal.rtos.unbounded:
        \\ret
        \\.popsection
    );
    if (options.case == .overlapping_alias) asm (
        \\.pushsection .ram_text,"ax",@progbits
        \\.type hal.rtos.alias_long,@function
        \\.type hal.rtos.alias_short,@function
        \\hal.rtos.alias_long:
        \\hal.rtos.alias_short:
        \\nop
        \\.size hal.rtos.alias_short, .-hal.rtos.alias_short
        \\la a0, fixture_flash_page
        \\ret
        \\.size hal.rtos.alias_long, .-hal.rtos.alias_long
        \\.popsection
    );
}

fn audit_root() linksection(if (options.case == .decoded_flash) ".ram_text.decoded" else ".ram_text") callconv(.c) void {
    switch (comptime options.case) {
        .adjacent_object => asm volatile (
            \\lui a0, %hi(fixture_before+4)
            \\lw a0, %lo(fixture_before+4)(a0)
            \\lbu a0, 0(a0)
            ::: .{ .x10 = true }),
        .unqualified_object => asm volatile (
            \\lui a0, %hi(plain_pointer)
            \\lw a0, %lo(plain_pointer)(a0)
            \\lbu a0, 0(a0)
            ::: .{ .x10 = true }),
        .literal_flash_pointer => asm volatile (
            \\lui a0, %hi(literal_pointer)
            \\lw a0, %lo(literal_pointer)(a0)
            \\lbu a0, 0(a0)
            ::: .{ .x10 = true }),
        .literal_ram_chain, .literal_ram_interior => asm volatile (
            \\lui a0, %hi(literal_chain_a)
            \\lw a0, %lo(literal_chain_a)(a0)
            \\lw a0, 0(a0)
            \\lbu a0, 0(a0)
            ::: .{ .x10 = true }),
        .stack_end_load => asm volatile (
            \\.local esp_rtos_interrupt_stack_setup
            \\esp_rtos_interrupt_stack_setup:
            \\1: auipc a0, %pcrel_hi(esp_riscv.interrupt_stack+4)
            \\lw a0, %pcrel_lo(1b)(a0)
            \\lbu a0, 0(a0)
            ::: .{ .x10 = true }),
        .wrong_stack_site => asm volatile (
            \\la sp, esp_riscv.interrupt_stack+4
            \\lw a0, 0(sp)
            ::: .{ .x10 = true }),
        .decoded_flash => asm volatile (
            \\auipc a0, 0x1800
            \\lw a0, 0(a0)
            ::: .{ .x10 = true }),
        .unknown_section => asm volatile ("la a0, unexpected" ::: .{ .x10 = true }),
        .disguised_flash_section => asm volatile ("la a0, orphan_irom" ::: .{ .x10 = true }),
        .unknown_address => asm volatile (
            \\1: auipc a0, 0
            \\.reloc 1b, R_RISCV_PCREL_HI20, outside_image
            ::: .{ .x10 = true }),
        .fake_panic_exit => lifecycle(),
        .non_code_function => asm volatile ("call data_function" ::: .{ .x1 = true }),
        .numeric_flash_gap => asm volatile (
            \\lui a0, 0x42500
            \\lw a0, 0(a0)
            ::: .{ .x10 = true }),
        .numeric_with_annotation => asm volatile (
            \\1: lui a0, 0x42000
            \\.reloc 1b, R_RISCV_RELAX, 0
            \\lw a0, 0x200(a0)
            ::: .{ .x10 = true }),
        .unsupported_got => asm volatile (
            \\1: auipc a0, %got_pcrel_hi(fixture_flash_page)
            \\lw a0, %pcrel_lo(1b)(a0)
            ::: .{ .x10 = true }),
        .unresolved_auipc => asm volatile (
            \\auipc a0, 0
            \\nop
            \\lw a0, 0(a0)
            ::: .{ .x10 = true }),
        else => unreachable,
    }
}

comptime {
    if (options.case == .scheduler_flash)
        @export(&in_flash, .{ .name = "hal.rtos.get_current_task" });
    if (options.case == .scheduler_lifecycle_call) {
        @export(&lifecycle, .{ .name = "hal.rtos.init" });
        @export(&scheduler_ram, .{ .name = "hal.rtos.yield_from_isr" });
    }
    switch (options.case) {
        .adjacent_object,
        .unqualified_object,
        .decoded_flash,
        .unknown_section,
        .disguised_flash_section,
        .unknown_address,
        .fake_panic_exit,
        .numeric_with_annotation,
        .numeric_flash_gap,
        .literal_flash_pointer,
        .literal_ram_chain,
        .literal_ram_interior,
        .non_code_function,
        .unsupported_got,
        .unresolved_auipc,
        => @export(&audit_root, .{ .name = "hal.rtos.audit_root" }),
        .stack_end_load, .wrong_stack_site => @export(&audit_root, .{ .name = "hal.rtos.interrupt_handler__struct_0.handler_fn" }),
        .untyped_scheduler, .required_root_missing => @export(&event_ram, .{ .name = "hal.rtos.is_initialized" }),
        else => {},
    }
    if (options.case == .fake_panic_exit) @export(&lifecycle, .{ .name = "hal.fixture.fail_fake" });
    @export(&npl_funcs, .{ .name = "hal.radio.ble.npl.funcs" });
    @export(&ext_funcs, .{ .name = "hal.radio.ble.controller.Fixture.ext_funcs" });
    @export(&eventq_put, .{ .name = "hal.radio.ble.npl.eventq_put" });
    for (npl_slots, 0..) |maybe_slot, i| {
        const slot = maybe_slot orelse continue;
        if (std.mem.eql(u8, slot.name, "eventq_put")) continue;
        if (i != 0 and npl_slots[i - 1] != null and std.mem.eql(u8, npl_slots[i - 1].?.name, slot.name)) continue;
        @export(if (slot.ram) &event_ram else &eventq_init, .{ .name = "hal.radio.ble.npl." ++ slot.name });
    }
    @export(&heap_vtable, .{ .name = "allocator.vtable" });
    @export(&hook_malloc, .{ .name = "hal.radio.fixture.hook_malloc" });
    @export(&hook_free, .{ .name = "hal.radio.fixture.hook_free" });
    @export(&assert_hook, .{ .name = "hal.radio.fixture.controller_assert" });
    @export(&random_hook, .{ .name = "hal.radio.fixture.random" });
    @export(&reset_modem_hook, .{ .name = "hal.radio.fixture.reset_modem" });
    @export(&memblock_get, .{ .name = "os_memblock_get" });
    @export(&memblock_put, .{ .name = "os_memblock_put" });
    @export(&flash_page, .{ .name = "fixture_flash_page" });
}
