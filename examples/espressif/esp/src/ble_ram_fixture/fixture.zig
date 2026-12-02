//! A linked image with the shape the BLE RAM check reads: the NPL and ExtFuncs tables, their
//! callbacks and the os_mempool entry points. `fixture_options.case` picks a clean image or
//! one that reaches flash in a particular way, so the check is tested on real links.
const options = @import("fixture_options");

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

noinline fn in_flash() u8 {
    return @as(*volatile u8, &sink).*;
}

noinline fn helper() linksection(".ram_text") void {
    switch (comptime options.case) {
        .clean => sink = read_through(unknown),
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
fn assert_hook() linksection(".ram_text") callconv(.c) void {}
fn random_hook() linksection(".ram_text") callconv(.c) void {}
fn reset_modem_hook() linksection(".ram_text") callconv(.c) void {}
fn memblock_get() linksection(".ram_text") callconv(.c) void {}
fn memblock_put() linksection(".ram_text") callconv(.c) void {}

const npl_funcs: [3]?Callback linksection(".dram1.fixture_npl") = .{ &eventq_put, &eventq_init, null };

const ExtFuncs = extern struct {
    version: u32 = 0x20250825,
    unused: [6]?*const anyopaque = @splat(null),
    assert: Callback = &assert_hook,
    random: Callback = &random_hook,
    ecc: [2]?*const anyopaque = @splat(null),
    reset_modem: Callback = &reset_modem_hook,
    magic: u32 = 0xa5a5a5a5,
};
const ext_funcs: ExtFuncs linksection(".dram1.fixture_ext") = .{};

comptime {
    @export(&npl_funcs, .{ .name = "hal.radio.ble.npl.funcs" });
    @export(&ext_funcs, .{ .name = "hal.radio.ble.controller.Fixture.ext_funcs" });
    @export(&eventq_put, .{ .name = "hal.radio.ble.npl.eventq_put" });
    @export(&eventq_init, .{ .name = "hal.radio.ble.npl.eventq_init" });
    @export(&memblock_get, .{ .name = "os_memblock_get" });
    @export(&memblock_put, .{ .name = "os_memblock_put" });
    @export(&flash_page, .{ .name = "fixture_flash_page" });
}
