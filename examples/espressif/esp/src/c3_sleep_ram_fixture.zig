const microzig = @import("microzig");
const fixture = @import("fixture");

pub const std_options = microzig.std_options(.{});
pub const panic = microzig.panic;
comptime {
    microzig.export_startup();
}

export var c3_fixture_flash_data: u32 linksection(".rodata.c3_fixture_data") = 1;
export const c3_fixture_flash_constant: u32 linksection(".rodata.c3_fixture_constant") = 2;

export fn c3_fixture_flash_call() void {
    asm volatile ("nop");
}

export fn @"hal.sleep_c3_deep.request"() linksection(if (fixture.kind == 5) ".text" else ".c3_sleep_iram") void {
    switch (fixture.kind) {
        0 => asm volatile ("call c3_fixture_flash_call" ::: .{ .ra = true, .memory = true }),
        1, 2 => {
            const name = if (fixture.kind == 1) "c3_fixture_flash_data" else "c3_fixture_flash_constant";
            asm volatile ("la t0, " ++ name ++ "\n lw t1, 0(t0)" ::: .{ .t0 = true, .t1 = true, .memory = true });
        },
        3, 4 => {
            const high = if (fixture.kind == 3) "lui t0, 0x42800" else "auipc t0, 0x1c80";
            asm volatile (high ++ "\n bnez a0, 1f\n lui t0, 0x40000\n nop\n1: jalr ra, -4(t0)" ::: .{ .ra = true, .t0 = true, .memory = true });
        },
        5 => asm volatile ("nop"),
        else => @compileError("unknown C3 RAM fixture"),
    }
}

pub fn main() void {
    @"hal.sleep_c3_deep.request"();
    @"hal.sleep_c3_deep.rtc_ticks_ram"();
    @"hal.sleep_c3_deep.Undo.restore"();
    @"hal.sleep_c3_deep.park_cpu"();
}

export fn @"hal.sleep_c3_deep.rtc_ticks_ram"() linksection(".c3_sleep_iram") void {
    asm volatile ("nop");
}
export fn @"hal.sleep_c3_deep.Undo.restore"() linksection(".c3_sleep_iram") void {
    asm volatile ("nop");
}
export fn @"hal.sleep_c3_deep.park_cpu"() linksection(".c3_sleep_iram") void {
    asm volatile ("nop");
}
