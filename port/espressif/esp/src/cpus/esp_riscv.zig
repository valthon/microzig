const shared = @import("shared-registers");
const std = @import("std");
const microzig = @import("microzig");

const cpu_config = @import("cpu-config");
const riscv32_common = @import("riscv32-common");

pub const rtt = @import("rtt");

pub fn p4_l2_at_entry() u32 {
    return chip_specific.l2_at_entry;
}

const has_clic = cpu_config.chip == .esp32_s31 or cpu_config.chip == .esp32_p4;
pub const is_s31 = cpu_config.chip == .esp32_s31;
const multicore_enabled = cpu_config.chip == .esp32_s31 and microzig.config.has_hal and microzig.options.hal.multicore.enable;
const clic = @import("esp_riscv/clic.zig");
const primary_entry = @import("s31_primary_entry.zig");
const clic_controller = if (has_clic) clic.Controller(microzig, @This(), chip_specific) else void;
extern fn clic_exception_entry() align(64) callconv(.naked) void;

/// Interrupt matrix and cpu interrupt controller registers, which are laid out differently
/// from chip to chip even though the cpu itself is the same.
const chip_specific = switch (cpu_config.chip) {
    .esp32_c3 => @import("esp_riscv/esp32_c3.zig"),
    .esp32_c6 => @import("esp_riscv/esp32_c6.zig"),
    .esp32_h2 => @import("esp_riscv/esp32_h2.zig"),
    .esp32_p4 => @import("esp_riscv/esp32_p4.zig"),
    .esp32_s31 => @import("esp_riscv/esp32_s31.zig"),
};

const interrupt_stack_options = microzig.options.cpu.interrupt_stack;
const root = @import("root");
const lp_companion_enabled = @hasDecl(root, "lp_deep_companion") and root.lp_deep_companion;

const usb_serial_jtag = if (microzig.config.has_hal and @hasDecl(microzig.hal, "usb_serial_jtag"))
    microzig.hal.usb_serial_jtag
else
    struct {};

pub const CPU_Options = struct {
    /// If not enabled, interrupts will use same stack. Otherwise, the
    /// interrupt handler will switch to a custom stack after pushing the
    /// TrapFrame. Nested interrupts use the interrupt stack as well. This
    /// feature uses mscratch to store the old stack pointer. While not in
    /// an interrupt, mscratch must be zero.
    interrupt_stack: struct {
        enable: bool = false,
        size: usize = 4096,
    } = .{},
};

pub const Exception = enum(u5) {
    InstructionFault = 0x1,
    IllegalInstruction = 0x2,
    Breakpoint = 0x3,
    LoadFault = 0x5,
    StoreFault = 0x7,
    UserEnvCall = 0x8,
    MachineEnvCall = 0xb,
};

/// Trap IDs shared with the vector table. On C6, IDs 3, 4 and 7 are
/// local CLINT interrupts and cannot be mapped or enabled through this
/// peripheral-interrupt API (C6 TRM v1.2 §1.6.2).
pub const Interrupt = @import("interrupt-encoding").Interrupt;

pub const InterruptHandler = union(enum) {
    /// No state is saved. Do everything yourself. Interrupts are disabled
    /// while it is executing.
    naked: *const fn () callconv(.naked) void,
    /// State pushed on the stack. Handler can be interrupted by higher
    /// priority interrupts.
    c: *const fn (*TrapFrame) callconv(.c) void,
};

pub const InterruptOptions = microzig.utilities.GenerateInterruptOptions(&.{
    .{ .InterruptEnum = enum { Exception }, .HandlerFn = InterruptHandler },
    .{ .InterruptEnum = Interrupt, .HandlerFn = InterruptHandler },
});

pub const interrupt = struct {
    pub const globally_enabled = riscv32_common.interrupt.globally_enabled;

    pub inline fn enable_interrupts() void {
        fence();
        csr.mstatus.set(.{ .mie = 1 });
    }

    pub inline fn disable_interrupts() void {
        csr.mstatus.clear(.{ .mie = 1 });
        fence();
    }

    pub fn is_enabled(int: Interrupt) bool {
        if (has_clic) return clic_controller.is_enabled(int);
        return chip_specific.cpu_int_enable().* & (@as(u32, 1) << @backingInt(int)) != 0;
    }

    /// Panics on C6 CLINT IDs, including in ReleaseSmall.
    pub fn enable(int: Interrupt) void {
        if (has_clic) return clic_controller.enable(int);
        require_peripheral_interrupt(int);
        shared.guarded_update(microzig.interrupt, shared.VolatileWord{ .ptr = chip_specific.cpu_int_enable() }, 0, @as(u32, 1) << @backingInt(int));
    }

    pub fn disable(int: Interrupt) void {
        if (has_clic) return clic_controller.disable(int);
        shared.guarded_update(microzig.interrupt, shared.VolatileWord{ .ptr = chip_specific.cpu_int_enable() }, @as(u32, 1) << @backingInt(int), 0);
    }

    /// Checks if a given interrupt is pending.
    pub fn is_pending(int: Interrupt) bool {
        if (has_clic) return clic_controller.is_pending(int);
        return chip_specific.cpu_int_eip_status().* & (@as(u32, 1) << @backingInt(int)) != 0;
    }

    /// Clears the pending state of claimed (executing) edge-type interrupt only.
    /// NOTE: Pending state of an unclaimed (not executing) edge type interrupt can be flushed,
    /// if required, by first disabling it and only then call clearing it.
    pub fn clear_pending(int: Interrupt) void {
        if (has_clic) return clic_controller.clear_pending(int);
        // C3 TRM §1.5.2; C6 TRM §1.6.2: pulse the clear bit.
        shared.clear_pending(microzig.interrupt, shared.VolatileWord{ .ptr = chip_specific.cpu_int_clear() }, @as(u32, 1) << @backingInt(int));
    }

    pub const Priority = if (has_clic) clic.Priority else enum(u4) {
        /// Setting this priority masks the interrupt.
        zero = 0,
        lowest = 1,
        highest = 15,

        _,
    };

    pub const dispatch_priority: Priority = .lowest;

    pub fn dispatch_masked() bool {
        if (has_clic) return clic_controller.dispatch_masked();
        return !globally_enabled() or get_priority_threshold() != .zero;
    }

    pub fn current_level() u3 {
        if (!has_clic) @compileError("hardware interrupt levels require CLIC");
        return clic_controller.current_level();
    }

    /// Interrupt line captured by the CLIC stub before enabling nesting.
    pub inline fn current_line(frame: *const TrapFrame) u12 {
        if (!has_clic) @compileError("saved interrupt lines require CLIC");
        return clic.cause_line(clic_context(frame).line);
    }

    /// Sets the priority of an interrupt. Interrupts with priorities zero or less than the priority
    /// threshold value in are masked.
    pub fn set_priority(int: Interrupt, priority: Priority) void {
        if (has_clic) return clic_controller.set_priority(int, priority);
        get_priority_register_for(int).* = @backingInt(priority);
    }

    pub fn get_priority(int: Interrupt) Priority {
        if (has_clic) return clic_controller.get_priority(int);
        return @fromBackingInt(@truncate(get_priority_register_for(int).*));
    }

    fn get_priority_register_for(int: Interrupt) *volatile u32 {
        std.debug.assert(@backingInt(int) != 0);
        return chip_specific.cpu_int_pri(@backingInt(int));
    }

    /// Set threshold for interrupt assertion. Only when the interrupt priority is equal to or
    /// higher than this threshold, the cpu will respond to this interrupt.
    pub fn set_priority_threshold(priority: Priority) void {
        if (has_clic) return clic_controller.set_priority_threshold(priority);
        chip_specific.cpu_int_thresh().* = @backingInt(priority);
    }

    pub fn get_priority_threshold() Priority {
        if (has_clic) return clic_controller.get_priority_threshold();
        return @fromBackingInt(@truncate(chip_specific.cpu_int_thresh().*));
    }

    pub const Type = @import("interrupt-encoding").Type;

    pub fn set_type(int: Interrupt, typ: Type) void {
        if (has_clic) return clic_controller.set_type(int, typ);
        const mask = @as(u32, 1) << @backingInt(int);
        shared.guarded_update(microzig.interrupt, shared.VolatileWord{ .ptr = chip_specific.cpu_int_type() }, mask, if (typ == .edge) mask else 0);
    }

    pub fn get_type(int: Interrupt) Type {
        if (has_clic) return clic_controller.get_type(int);
        return @import("interrupt-encoding").type_from_bits(chip_specific.cpu_int_type().*, int);
    }

    /// Peripheral interrupt sources of this chip that can be routed to a cpu interrupt.
    pub const Source = chip_specific.Source;

    /// Panics when mapping to a C6 CLINT ID; null still unmaps a source.
    pub fn map(source: Source, maybe_int: ?Interrupt) void {
        if (has_clic) return clic_controller.map(source, maybe_int);
        if (maybe_int) |int| require_peripheral_interrupt(int);
        chip_specific.source_map(source).* = if (maybe_int) |int| @backingInt(int) else 0;
    }

    fn require_peripheral_interrupt(int: Interrupt) void {
        switch (cpu_config.chip) {
            .esp32_c3 => {},
            .esp32_c6 => if (!chip_specific.is_peripheral_interrupt(@backingInt(int)))
                @panic("ESP32-C6 CPU interrupt IDs 3, 4 and 7 are CLINT interrupts, not peripheral interrupts"),
            .esp32_s31, .esp32_p4 => unreachable, // CLIC checks the parked line in its controller.
            .esp32_h2 => if (!chip_specific.is_peripheral_interrupt(@backingInt(int)))
                @panic("ESP32-H2 CPU interrupt IDs 3, 4, 6 and 7 are reserved"),
        }
    }

    pub fn get_mapped_interrupt(source: Source) ?Interrupt {
        if (has_clic) return clic_controller.get_mapped_interrupt(source);
        const bits = chip_specific.source_map(source).*;
        if (cpu_config.chip == .esp32_h2 and @as(u5, @truncate(bits)) == chip_specific.sdk_disabled_interrupt) return null;
        return @import("interrupt-encoding").interrupt_from_map_bits(bits);
    }

    pub const Status = struct {
        reg: chip_specific.SourceStatus,

        pub fn init() Status {
            return .{ .reg = chip_specific.source_status() };
        }

        pub inline fn init_resident() Status {
            return .{ .reg = @call(.always_inline, chip_specific.source_status, .{}) };
        }

        pub fn is_set(status: Status, source: Source) bool {
            return status.reg & (@as(chip_specific.SourceStatus, 1) << @as(std.math.Log2Int(chip_specific.SourceStatus), @intCast(@backingInt(source)))) != 0;
        }
    };

    pub fn expect_handler(comptime int: Interrupt, comptime expected_handler: InterruptHandler) void {
        const actual_handler = interrupt_at(@tagName(int));
        if (!std.meta.eql(actual_handler, expected_handler))
            @compileError(std.fmt.comptimePrint("interrupt {t} not set to the expected handler", .{int}));
    }
};

pub const nop = riscv32_common.nop;
pub const wfi = riscv32_common.wfi;
pub const fence = riscv32_common.fence;

pub const startup_logic = struct {
    extern fn microzig_main() noreturn;

    comptime {
        if (cpu_config.boot_mode == .direct) {
            if (microzig.config.ram_image) {
                @compileError("RAM images are not supported in direct boot mode");
            }

            // See this:
            // https://github.com/espressif/esp32c3-direct-boot-example

            // Direct Boot: does not support Security Boot and programs run directly in flash. To enable this mode, make
            // sure that the first two words of the bin file downloading to flash (address: 0x42000000) are 0xaedb041d.

            // In this case, the ROM bootloader sets up Flash MMU to map 4 MB of Flash to
            // addresses 0x42000000 (for code execution) and 0x3C000000 (for read-only data
            // access). The bootloader then jumps to address 0x42000008, i.e. to the
            // instruction at offset 8 in flash, immediately after the magic numbers.

            asm (
                \\.extern _start
                \\.section microzig_flash_start
                \\.align 4
                \\.byte 0x1d, 0x04, 0xdb, 0xae
                \\.byte 0x1d, 0x04, 0xdb, 0xae
            );
        }
    }

    const _start_link_section = if (cpu_config.chip == .esp32_p4)
        ".boot.text"
    else if (microzig.config.ram_image)
        "microzig_ram_start"
    else
        "microzig_flash_start";

    fn _start() linksection(_start_link_section) callconv(.naked) noreturn {
        asm volatile (
            \\.option push
            \\.option norelax
            \\la gp, __global_pointer$
            \\.option pop
        );

        if (comptime multicore_enabled) asm volatile (primary_entry.reset_guard
            :
            : [wrong_core_primary] "i" (&wrong_core_primary),
            : .{ .x5 = true, .memory = true });

        asm volatile (
            \\mv sp, %[eos]
            \\
            :
            : [eos] "r" (@as(u32, @intFromPtr(microzig.utilities.end_of_stack))),
        );

        asm volatile (
            \\jr %[start_c]
            :
            : [start_c] "r" (@as(u32, @intFromPtr(if (cpu_config.chip == .esp32_p4) &p4_start else &_start_c))),
        );
    }

    // Like IDF's IRAM call_start_cpu0/ext_mem_init, finish cache setup before
    // using flash code/data or starting clocks and other CPUs. Our BSS helper
    // lives in flash, so this small entry runs even before that helper.
    fn p4_start() linksection(".boot.text") callconv(.c) noreturn {
        interrupt.disable_interrupts();
        chip_specific.configure_l2();
        _start_c();
    }

    fn _start_c() callconv(.c) noreturn {
        if (comptime multicore_enabled) require_primary_entry();
        interrupt.disable_interrupts();
        if (comptime lp_companion_enabled and @hasDecl(root, "lp_companion_bench_watchdog") and root.lp_companion_bench_watchdog)
            lp_companion_bench_arm_watchdog();

        switch (cpu_config.boot_mode) {
            .direct => microzig.utilities.initialize_system_memories(.all),
            .image => microzig.utilities.initialize_system_memories(.bss_only),
        }

        if (comptime lp_companion_enabled) {
            if (cpu_config.chip != .esp32_c6 or cpu_config.boot_mode != .image or microzig.config.ram_image)
                @compileError("ESP32-C6 LP companion requires a C6 flash image boot");
            lp_companion_capture_boot();
        }

        if (has_clic) {
            if (microzig.config.has_hal and @hasDecl(microzig.hal, "system") and @hasDecl(microzig.hal.system, "early_init"))
                microzig.hal.system.early_init();
            csr.mstatus.modify(.{ .fs = .initial });
        }

        init_interrupts();

        if (cpu_config.chip == .esp32_s31) @import("esp_riscv/s31_protection.zig").init();

        interrupt.enable_interrupts();

        microzig_main();
    }
};

pub fn export_startup_logic() void {
    @export(&startup_logic._start, .{ .name = "_start" });
}

const initial_fp_registers = blk: {
    var assembly: []const u8 = "";
    for (0..32) |index| assembly = assembly ++ std.fmt.comptimePrint("fmv.w.x f{d}, zero\n", .{index});
    break :blk assembly ++ "csrw fcsr, zero\n";
};

/// Secondary reset entry: no stack access before acquired launch publication.
pub fn core1_entry() align(64) linksection(".ram_text") callconv(.naked) noreturn {
    asm volatile (
        \\csrci mstatus, 8
        \\.option push
        \\.option norelax
        \\la gp, __global_pointer$
        \\.option pop
        \\la t0, s31_launch_state
        \\lw t1, 0(t0)
        \\fence r, rw
        \\li t2, 1
        \\beq t1, t2, 1f
        \\li t2, 2
        \\bne t1, t2, 2f
        \\1:
        \\la t0, s31_core1_sp
        \\lw sp, 0(t0)
        \\csrw mscratch, zero
        \\li t0, 0x6000
        \\csrc mstatus, t0
        \\li t0, 0x2000
        \\csrs mstatus, t0
    ++ "\n" ++ initial_fp_registers ++ "\n" ++
        \\li t0, 0x6000
        \\csrc mstatus, t0
        \\li t0, 0x2000
        \\csrs mstatus, t0
        \\j s31_secondary_main
        \\2:
        \\wfi
        \\j 2b
    );
}

/// Local initialization only; shared BSS, clocks and APM remain core-0 owned.
pub fn init_secondary_interrupts() void {
    // ESP-IDF v6.1.1 riscv/rv_utils.h and esp_private/interrupt_clic.h.
    csr.Csr(0x7c1, u32).set_raw((1 << 4) | (1 << 5) | (1 << 12));
    csr.Csr(0x7e1, u32).clear_raw(1 << 4);
    csr.mstatus.modify(.{ .fs = .initial });
    csr.mtvec.write_raw(@as(u32, @intFromPtr(&core1_exception_entry)) | 3);
    csr.Csr(0x307, u32).write_raw(@intFromPtr(&_core1_vector_table));
    @import("esp_riscv/s31_protection.zig").init_secondary() catch
        microzig.hal.system.multicore.secondary_fault(.protection);
    clic_controller.init();
    for (std.enums.values(interrupt.Source)) |source| interrupt.map(source, null);
    interrupt.set_priority_threshold(.zero);
    csr.mscratch.write_raw(0);
    fence();
}

extern fn core1_exception_entry() align(64) callconv(.naked) void;

/// Gets interrupts into a known state after the bootloader.
fn init_interrupts() void {
    if (comptime multicore_enabled) require_primary_entry();
    if (has_clic) {
        csr.mtvec.write_raw(@as(u32, @intFromPtr(&clic_exception_entry)) | 3);
        csr.Csr(0x307, u32).write_raw(@intFromPtr(&_vector_table)); // mtvt
        clic_controller.init();
        for (std.enums.values(interrupt.Source)) |source| interrupt.map(source, null);
        interrupt.set_priority_threshold(.zero);
        if (interrupt_stack_options.enable) csr.mscratch.write_raw(0);
        fence();
        return;
    }

    if (cpu_config.chip != .esp32_c3) {
        chip_specific.init_interrupt_matrix();
        fence();
    }

    // unmap all sources
    for (std.enums.values(interrupt.Source)) |source| {
        interrupt.map(source, null);
    }

    interrupt.set_priority_threshold(.zero);

    for (std.enums.values(Interrupt)) |int| {
        interrupt.set_type(int, .level);
        interrupt.set_priority(int, .lowest);
        interrupt.disable(int);
    }

    csr.mtvec.write(.{
        .mode = .vectored,
        .base = @intCast(@intFromPtr(&_vector_table) >> 2),
    });

    if (cpu_config.chip != .esp32_c3) {
        // C6 TRM v1.2 §1.5.2, §1.6.2: route external interrupts to M mode
        // and unmask them at the core. H2 TRM v1.2 §§1.5.2, 1.7 likewise
        // leaves local CLINT IDs 0, 3, 4 and 7 outside the matrix.
        csr.Csr(0x303, u32).write_raw(0); // mideleg
        csr.Csr(0x304, u32).write_raw(chip_specific.peripheral_interrupt_mask); // mie
    }

    if (interrupt_stack_options.enable) {
        csr.mscratch.write_raw(0);
    }
}

pub const TrapFrame = extern struct {
    ra: usize,
    t0: usize,
    t1: usize,
    t2: usize,
    t3: usize,
    t4: usize,
    t5: usize,
    t6: usize,
    a0: usize,
    a1: usize,
    a2: usize,
    a3: usize,
    a4: usize,
    a5: usize,
    a6: usize,
    a7: usize,
};

fn clic_context(frame: *const TrapFrame) *const clic.TrapContext {
    const Entry = extern struct {
        context: clic.TrapContext,
        registers: TrapFrame,
    };
    const entry: *const Entry = @fieldParentPtr("registers", frame);
    return &entry.context;
}

/// Statically allocated interrupt stack of the requested size. Used when the
/// interrupt stack option is enabled.
pub var interrupt_stack: [std.mem.alignForward(usize, interrupt_stack_options.size, 16)]u8 align(16) linksection(if (cpu_config.chip == .esp32_s31) ".bss.interrupt_stack" else ".ram_vectors") = undefined;

fn _vector_table() align(256) linksection(".ram_vectors") callconv(.naked) void {
    const interrupt_jump_asm, const interrupt_c_stubs_asm = comptime blk: {
        var interrupt_jump_asm: []const u8 = "";
        var interrupt_c_stubs_asm: []const u8 = "";

        if (has_clic) {
            @setEvalBranchQuota(10_000);
            interrupt_jump_asm = ".rept 17\n.word _clic_reserved_stub\n.endr\n";
            @export(&unhandled, .{ .name = "_clic_unhandled_c" });
            interrupt_c_stubs_asm =
                \\_clic_reserved_stub:
                \\    addi sp, sp, -16*4
                \\    sw ra, 0(sp)
                \\    la ra, _clic_unhandled_c
                \\    j trap_common
                \\
            ++ clic.stub_alignment ++ ".globl clic_exception_entry\nclic_exception_entry:\n";
        }

        const usj_slot = if (@hasDecl(usb_serial_jtag, "interrupt_slot") and @hasDecl(usb_serial_jtag, "interrupt_handler")) usb_serial_jtag.interrupt_slot else null;
        for (@typeInfo(InterruptOptions).@"struct".field_names) |field_name| {
            const configured = interrupt_at(field_name);
            const handler: InterruptHandler = if (usj_slot != null and std.mem.eql(u8, field_name, @tagName(usj_slot.?))) usj_irq: {
                if (configured != null or (lp_companion_enabled and usj_slot.? == .interrupt31))
                    @compileError("usb_serial_jtag_log_interrupt conflicts with an installed handler");
                if ((cpu_config.chip == .esp32_c6 or cpu_config.chip == .esp32_h2) and
                    !chip_specific.is_peripheral_interrupt(@backingInt(usj_slot.?)))
                    @compileError("usb_serial_jtag_log_interrupt requires a peripheral interrupt slot");
                if (has_clic and clic.matrix_line(@backingInt(usj_slot.?)) == chip_specific.parked_line)
                    @compileError("usb_serial_jtag_log_interrupt requires a peripheral interrupt slot");
                break :usj_irq .{ .c = &usb_serial_jtag.interrupt_handler };
            } else if (lp_companion_enabled and std.mem.eql(u8, field_name, "interrupt31")) companion_irq: {
                if (configured != null)
                    @compileError("ESP32-C6 LP companion reserves HP interrupt 31");
                break :companion_irq .{ .c = &companion_hp_irq };
            } else configured orelse .{ .c = &unhandled };
            switch (handler) {
                .naked => |naked_handler| {
                    @export(naked_handler, .{
                        .name = std.fmt.comptimePrint("_{s}_handler_naked", .{field_name}),
                    });

                    if (has_clic) {
                        if (std.mem.eql(u8, field_name, "Exception"))
                            @compileError("CLIC requires a C exception handler");
                        interrupt_jump_asm = interrupt_jump_asm ++ std.fmt.comptimePrint(".word _{s}_handler_naked\n", .{field_name});
                    } else {
                        interrupt_jump_asm = interrupt_jump_asm ++ std.fmt.comptimePrint(
                            \\.balign 4
                            \\    j _{s}_handler_naked
                            \\
                        , .{field_name});
                    }
                },
                .c => |c_handler| {
                    @export(c_handler, .{
                        .name = std.fmt.comptimePrint("_{s}_handler_c", .{field_name}),
                    });

                    if (has_clic) {
                        if (!std.mem.eql(u8, field_name, "Exception"))
                            interrupt_jump_asm = interrupt_jump_asm ++ std.fmt.comptimePrint(".word _{s}_stub\n", .{field_name});
                    } else {
                        interrupt_jump_asm = interrupt_jump_asm ++ std.fmt.comptimePrint(
                            \\.balign 4
                            \\    j _{s}_stub
                            \\
                        , .{field_name});
                    }

                    interrupt_c_stubs_asm = interrupt_c_stubs_asm ++ std.fmt.comptimePrint(
                        \\_{[name]s}_stub:
                        \\    addi sp, sp, -16*4
                        \\    sw ra, 0(sp)
                        \\    la ra, _{[name]s}_handler_c
                        \\    j trap_common
                        \\
                    , .{ .name = field_name });
                },
            }
        }

        @export(&_handle_interrupt, .{ .name = "_handle_interrupt" });

        break :blk .{ interrupt_jump_asm, interrupt_c_stubs_asm };
    };

    asm volatile (interrupt_jump_asm ++ interrupt_c_stubs_asm ++
            \\trap_common:
            \\    sw t0, 1*4(sp)
            \\    sw t1, 2*4(sp)
            \\    sw t2, 3*4(sp)
            \\    sw t3, 4*4(sp)
            \\    sw t4, 5*4(sp)
            \\    sw t5, 6*4(sp)
            \\    sw t6, 7*4(sp)
            \\    sw a0, 8*4(sp)
            \\    sw a1, 9*4(sp)
            \\    sw a2, 10*4(sp)
            \\    sw a3, 11*4(sp)
            \\    sw a4, 12*4(sp)
            \\    sw a5, 13*4(sp)
            \\    sw a6, 14*4(sp)
            \\    sw a7, 15*4(sp)
            \\
            \\    mv a0, sp       # Pass a pointer to TrapFrame to the handler function
            \\    mv a1, ra       # Save address of handler function
            \\
        ++ (if (has_clic) clic.save_trap_context else "") ++ (if (multicore_enabled)
            \\    csrr t0, mhartid
            \\    beqz t0, 6f
            \\    csrr t0, mscratch
            \\    bnez t0, 7f
            \\    csrw mscratch, sp
            \\    la t0, s31_core1_irq_sp
            \\    lw sp, 0(t0)
            \\    jal ra, _handle_interrupt
            \\    csrrw sp, mscratch, zero
            \\    j 8f
            \\7:
            \\    jal ra, _handle_interrupt
            \\    j 8f
            \\6:
            \\
        else
            "") ++ (if (interrupt_stack_options.enable)
            // switch to interrupt stack if not nested
            \\    csrr t0, mscratch
            \\    bnez t0, 1f
            \\    csrw mscratch, sp
            \\    la sp, %[interrupt_stack_top]
            \\    jal ra, _handle_interrupt
            \\    csrrw sp, mscratch, x0
            \\    j 2f
            \\1:
            \\    jal ra, _handle_interrupt
            \\2:
            \\
        else
            \\    jal ra, _handle_interrupt
            \\
        ) ++ (if (has_clic) "8:\n" ++ clic.restore_trap_context else "") ++
            \\
            \\    lw ra, 0*4(sp)
            \\    lw t0, 1*4(sp)
            \\    lw t1, 2*4(sp)
            \\    lw t2, 3*4(sp)
            \\    lw t3, 4*4(sp)
            \\    lw t4, 5*4(sp)
            \\    lw t5, 6*4(sp)
            \\    lw t6, 7*4(sp)
            \\    lw a0, 8*4(sp)
            \\    lw a1, 9*4(sp)
            \\    lw a2, 10*4(sp)
            \\    lw a3, 11*4(sp)
            \\    lw a4, 12*4(sp)
            \\    lw a5, 13*4(sp)
            \\    lw a6, 14*4(sp)
            \\    lw a7, 15*4(sp)
            \\
            \\    addi sp, sp, 16*4 # This removes the frame we allocated from the stack
            \\
            \\    mret
        :
        : [interrupt_stack_top] "i" (if (interrupt_stack_options.enable)
            interrupt_stack[interrupt_stack.len..].ptr
          else {}),
    );
}

fn _core1_vector_table() align(256) linksection(".ram_vectors") callconv(.naked) void {
    const table, const stubs = comptime blk: {
        var table: []const u8 = ".rept 17\n.word _core1_reserved_stub\n.endr\n";
        var stubs: []const u8 = "_core1_reserved_stub:\naddi sp, sp, -64\nsw ra, 0(sp)\nla ra, _clic_unhandled_c\nj trap_common\n";
        for (@typeInfo(InterruptOptions).@"struct".field_names) |name| {
            const handler = secondary_interrupt_at(name) orelse InterruptHandler{ .c = &unhandled };
            const symbol = "_core1_" ++ name;
            switch (handler) {
                .c => |function| {
                    @export(function, .{ .name = symbol ++ "_c" });
                    if (std.mem.eql(u8, name, "Exception"))
                        stubs = stubs ++ ".balign 64\n.globl core1_exception_entry\ncore1_exception_entry:\n"
                    else
                        table = table ++ ".word " ++ symbol ++ "_stub\n";
                    stubs = stubs ++ symbol ++ "_stub:\naddi sp, sp, -64\nsw ra, 0(sp)\nla ra, " ++ symbol ++ "_c\nj trap_common\n";
                },
                .naked => |function| {
                    if (std.mem.eql(u8, name, "Exception")) @compileError("CLIC requires a C exception handler");
                    @export(function, .{ .name = symbol });
                    table = table ++ ".word " ++ symbol ++ "\n";
                },
            }
        }
        break :blk .{ table, stubs };
    };
    asm volatile (table ++ stubs);
}

/// Fatal paths never resume the interrupted context. Take over its logger
/// before the first diagnostic, including diagnostics preceding @panic.
pub fn prepare_panic() void {
    interrupt.disable_interrupts();
    if (multicore_enabled and chip_specific.core_id() == 1)
        microzig.hal.system.multicore.secondary_fault(.exception);
    if (@hasDecl(usb_serial_jtag, "logger") and @hasDecl(usb_serial_jtag.logger, "prepare_panic"))
        usb_serial_jtag.logger.prepare_panic();
}

fn unhandled(frame: *TrapFrame) linksection(".ram_text") callconv(.c) void {
    if (multicore_enabled and chip_specific.core_id() == 1)
        microzig.hal.system.multicore.secondary_fault(.unhandled_trap);
    prepare_panic();
    if (has_clic) {
        const context = clic_context(frame);
        const line = interrupt.current_line(frame);
        if (context.is_interrupt()) {
            std.log.err("unhandled interrupt {} occurred!", .{line});
        } else {
            std.log.err("unhandled exception {d} at {x}, mtval {x}", .{ line, context.mepc, context.mtval });
        }
        @panic("unhandled trap");
    }

    const mcause = csr.mcause.read();
    if (mcause.is_interrupt != 0) {
        std.log.err("unhandled interrupt {} occurred!", .{mcause.code});
    } else {
        const exception: Exception = @fromBackingInt(@truncate(mcause.code));
        std.log.err("unhandled exception {s} occurred at {x}!", .{ @tagName(exception), csr.mepc.read_raw() });

        switch (exception) {
            .InstructionFault => std.log.err("faulting address: {x}", .{csr.mtval.read_raw()}),
            .LoadFault => std.log.err("faulting address: {x}", .{csr.mtval.read_raw()}),
            else => {},
        }
    }

    @panic("unhandled trap");
}

fn _handle_interrupt(
    trap_frame: *TrapFrame,
    handler: *const fn (*TrapFrame) callconv(.c) void,
) linksection(".ram_text") callconv(.c) void {
    if (has_clic) {
        if (clic_context(trap_frame).is_interrupt()) interrupt.enable_interrupts();
        handler(trap_frame);
        interrupt.disable_interrupts();
        return;
    }

    const mcause = csr.mcause.read();
    if (mcause.is_interrupt != 0) {
        // interrupt

        const int: Interrupt = @fromBackingInt(@truncate(mcause.code));
        const priority = interrupt.get_priority(int);

        // low priority interrupts can be preempted by higher priority interrupts
        if (@backingInt(priority) < 15) {
            const mepc = csr.mepc.read_raw();
            const mstatus = csr.mstatus.read_raw();
            const mtval = csr.mtval.read_raw();

            const prev_thresh = interrupt.get_priority_threshold();
            interrupt.set_priority_threshold(@fromBackingInt(@backingInt(priority) + 1));

            interrupt.enable_interrupts();

            handler(trap_frame);

            interrupt.disable_interrupts();

            interrupt.set_priority_threshold(prev_thresh);

            csr.mepc.write_raw(mepc);
            csr.mstatus.write_raw(mstatus);
            csr.mtval.write_raw(mtval);
            csr.mcause.write(mcause);
        } else {
            handler(trap_frame);
        }
    } else {
        // exception
        handler(trap_frame);
    }
}

pub const csr = struct {
    pub const cycle = riscv32_common.csr.cycle;
    pub const mvendorid = riscv32_common.csr.mvendorid;
    pub const marchid = riscv32_common.csr.marchid;
    pub const mimpid = riscv32_common.csr.mimpid;
    pub const mhartid = riscv32_common.csr.mhartid;
    pub const satp = riscv32_common.csr.satp;
    pub const mstatus = riscv32_common.csr.mstatus;
    pub const misa = riscv32_common.csr.misa;
    pub const mtvec = riscv32_common.csr.mtvec;

    pub const mscratch = riscv32_common.csr.mscratch;
    pub const mepc = riscv32_common.csr.mepc;
    pub const mcause = riscv32_common.csr.mcause;
    pub const mtval = riscv32_common.csr.mtval;

    pub const pmpcfg0 = riscv32_common.csr.pmpcfg0;
    pub const pmpcfg1 = riscv32_common.csr.pmpcfg1;
    pub const pmpcfg2 = riscv32_common.csr.pmpcfg2;
    pub const pmpcfg3 = riscv32_common.csr.pmpcfg3;

    pub const pmpaddr0 = riscv32_common.csr.pmpaddr0;
    pub const pmpaddr1 = riscv32_common.csr.pmpaddr1;
    pub const pmpaddr2 = riscv32_common.csr.pmpaddr2;
    pub const pmpaddr3 = riscv32_common.csr.pmpaddr3;
    pub const pmpaddr4 = riscv32_common.csr.pmpaddr4;
    pub const pmpaddr5 = riscv32_common.csr.pmpaddr5;
    pub const pmpaddr6 = riscv32_common.csr.pmpaddr6;
    pub const pmpaddr7 = riscv32_common.csr.pmpaddr7;
    pub const pmpaddr8 = riscv32_common.csr.pmpaddr8;
    pub const pmpaddr9 = riscv32_common.csr.pmpaddr9;
    pub const pmpaddr10 = riscv32_common.csr.pmpaddr10;
    pub const pmpaddr11 = riscv32_common.csr.pmpaddr11;
    pub const pmpaddr12 = riscv32_common.csr.pmpaddr12;
    pub const pmpaddr13 = riscv32_common.csr.pmpaddr13;
    pub const pmpaddr14 = riscv32_common.csr.pmpaddr14;
    pub const pmpaddr15 = riscv32_common.csr.pmpaddr15;

    pub const tselect = riscv32_common.csr.tselect;
    pub const tdata1 = riscv32_common.csr.tdata1;
    pub const tdata2 = riscv32_common.csr.tdata2;
    pub const tcontrol = Csr(0x7A5, packed struct {
        reserved0: u3 = 0,
        mte: u1 = 0,
        reserved1: u3 = 0,
        mpte: u1 = 0,
        reserved2: u24 = 0,
    });

    pub const dcsr = riscv32_common.csr.dcsr;
    pub const dpc = riscv32_common.csr.dpc;
    pub const dscratch0 = riscv32_common.csr.dscratch0;
    pub const dscratch1 = riscv32_common.csr.dscratch1;

    pub const mpcer = Csr(0x7E0, packed struct {
        cycle: u1 = 0,
        inst: u1 = 0,
        ld_hazard: u1 = 0,
        jmp_hazard: u1 = 0,
        idle: u1 = 0,
        load: u1 = 0,
        store: u1 = 0,
        jmp_uncond: u1 = 0,
        branch: u1 = 0,
        branch_taken: u1 = 0,
        inst_comp: u1 = 0,
        reserved0: u21 = 0,
    });
    pub const mpcmr = Csr(0x7E1, packed struct {
        count_en: u1 = 0,
        count_sat: u1 = 0,
        reserved0: u30 = 0,
    });
    pub const mpccr = Csr(0x7E2, u32);

    pub const cpu_gpio_oen = Csr(0x803, u32);
    pub const cpu_gpio_in = Csr(0x804, u32);
    pub const cpu_gpio_out = Csr(0x805, u32);

    pub const Csr = riscv32_common.csr.Csr;
};

fn doorbell_handler(_: *TrapFrame) callconv(.c) void {
    const bits = microzig.hal.system.multicore.receive();
    if (bits != 0) if (microzig.options.hal.multicore.on_doorbell) |callback| callback(bits);
}

fn require_primary_entry() void {
    if (chip_specific.core_id() != 0)
        wrong_core_primary();
    asm volatile ("" ::: .{ .memory = true });
}

fn wrong_core_primary() callconv(.c) noreturn {
    microzig.hal.system.multicore.secondary_fault(.primary_handler_wrong_core);
}

fn handler_address(comptime handler: InterruptHandler) *const anyopaque {
    return switch (handler) {
        .c => |function| @ptrCast(function),
        .naked => |function| @ptrCast(function),
    };
}

fn secondary_interrupt_at(comptime name: []const u8) ?InterruptHandler {
    const configured = @field(microzig.options.hal.core1_interrupts, name);
    if (configured) |handler| {
        if (handler_address(handler) == handler_address(microzig.hal.rtos.interrupt_handler))
            @compileError("core1 cannot install the core0 RTOS interrupt handler");
        if (handler_address(handler) == @as(*const anyopaque, @ptrCast(&microzig.hal.usb_serial_jtag.interrupt_handler)))
            @compileError("core1 cannot install the core0 USB logger interrupt handler");
        if (handler_address(handler) == @as(*const anyopaque, @ptrCast(&startup_logic._start)))
            @compileError("core1 cannot install the core0 reset entry");
    }
    if (std.mem.eql(u8, name, "interrupt6") and configured != null)
        @compileError("core1 CLIC line 22 is parked");
    if (microzig.options.hal.multicore.enable and std.mem.eql(u8, name, "interrupt30")) {
        if (configured != null) @compileError("core1 doorbell slot conflicts with handler");
        return .{ .c = &doorbell_handler };
    }
    return configured;
}

fn interrupt_at(comptime name: []const u8) ?InterruptHandler {
    if (multicore_enabled and std.mem.eql(u8, name, "interrupt30")) {
        if (@field(microzig.options.interrupts, name) != null) @compileError("core0 doorbell slot conflicts with handler");
        return .{ .c = &doorbell_handler };
    }
    if (microzig.config.has_hal and @hasDecl(microzig.hal, "interrupt_at") and microzig.hal.compatibility.chip == .esp32_h2)
        return microzig.hal.interrupt_at(name);
    return @field(microzig.options.interrupts, name);
}

extern fn lp_companion_bench_arm_watchdog() void;
extern fn lp_companion_capture_boot() void;
extern fn lp_companion_hp_irq(*TrapFrame) void;

fn companion_hp_irq(frame: *TrapFrame) callconv(.c) void {
    lp_companion_hp_irq(frame);
}
