//! The fixture images the BLE RAM check is tested on.
pub const Case = enum {
    /// Every callback and everything it reaches stays in RAM.
    clean,
    fault_finish_flash,
    /// A trap stage that mtvec cannot hold.
    fault_stage_misaligned,
    /// One branch leaves a pointer unknown and the other points it at flash; both reach a load.
    branch_join,
    /// A flash address passed in a0 to a tail-called RAM helper that reads through it.
    tail_call_argument,
    /// A flash pointer spilled to the stack, reloaded into another register and read.
    stack_spill,
    /// A RAM data object holding a flash address that a callback reads through.
    data_pointer,
    /// A call into a flash function that is not a documented exit.
    flash_call,
    wifi_arbitration_flash,
    wifi_table_flash,
    /// The allocator vtable leads to a heap function that calls flash.
    heap_flash_call,
    /// A `lui` past the end of flash whose load offset reaches back into it.
    numeric_address,
    /// A scheduler function in flash, retained without a call from a checked root.
    scheduler_flash,
    /// A scheduler RAM function calling a flash lifecycle function.
    scheduler_lifecycle_call,
    scheduler_missing,
    adjacent_object,
    unqualified_object,
    decoded_flash,
    unknown_section,
    disguised_flash_section,
    unknown_address,
    fake_panic_exit,
    overlapping_alias,
    missing_npl_callback,
    missing_ext_callback,
    missing_hci_drop_aliases,
    numeric_with_annotation,
    unsupported_got,
    unresolved_auipc,
    zero_sized_root,
    numeric_flash_gap,
    literal_flash_pointer,
    /// A RAM object holding another RAM object's address as a number, which holds a flash one.
    literal_ram_chain,
    /// The same chain through a number that points four bytes into the second object.
    literal_ram_interior,
    stack_end_load,
    non_code_function,
    executable_object_jump,
    untyped_scheduler,
    required_root_missing,
    wrong_stack_site,
    clean_direct_boot_copy,
    wrong_direct_boot_copy,
    truncated_direct_boot_copy,
    extra_ram_outside_copy,
    extra_ram_wrong_load,

    pub fn requires_scheduler(case: Case) bool {
        return switch (case) {
            .wifi_arbitration_flash,
            .wifi_table_flash,
            .scheduler_flash,
            .scheduler_lifecycle_call,
            .scheduler_missing,
            .adjacent_object,
            .unqualified_object,
            .decoded_flash,
            .unknown_section,
            .disguised_flash_section,
            .unknown_address,
            .fake_panic_exit,
            .overlapping_alias,
            .numeric_with_annotation,
            .unsupported_got,
            .unresolved_auipc,
            => true,
            .zero_sized_root, .numeric_flash_gap, .literal_flash_pointer, .literal_ram_chain, .literal_ram_interior, .stack_end_load, .non_code_function => true,
            .executable_object_jump, .untyped_scheduler, .required_root_missing, .wrong_stack_site => true,
            else => false,
        };
    }

    pub fn diagnostic(case: Case) ?[]const u8 {
        return switch (case) {
            .clean, .clean_direct_boot_copy => null,
            .fault_finish_flash => "callback esp_riscv.fault.finish is outside RAM code",
            .fault_stage_misaligned => "is not aligned to 256 bytes",
            .branch_join,
            .tail_call_argument,
            .stack_spill,
            .data_pointer,
            .flash_call,
            .heap_flash_call,
            .wifi_arbitration_flash,
            .scheduler_lifecycle_call,
            .adjacent_object,
            .unqualified_object,
            .decoded_flash,
            .disguised_flash_section,
            .fake_panic_exit,
            .overlapping_alias,
            .stack_end_load,
            .wrong_stack_site,
            => "references flash",
            .numeric_address, .numeric_with_annotation, .numeric_flash_gap => "forms an address within 2 KiB of flash",
            .scheduler_flash => "is outside RAM text",
            .scheduler_missing => "MissingSchedulerRoots",
            .wifi_table_flash => "vendor table g_wifi_osi_funcs is outside readable RAM data",
            .missing_npl_callback => "MissingNplCallback",
            .missing_ext_callback => "MissingExtCallback",
            .missing_hci_drop_aliases => "MissingHciCallback",
            .unknown_section => "references unknown section",
            .unknown_address => "references unknown address",
            .unsupported_got => "relocation type 20",
            .unresolved_auipc => "has an unresolved AUIPC",
            .zero_sized_root => "has no function extent",
            .literal_flash_pointer, .literal_ram_chain, .literal_ram_interior => "contains literal flash pointer",
            .non_code_function, .executable_object_jump => "without a containing executable function",
            .untyped_scheduler => "has no function type",
            .required_root_missing => "missing required scheduler entry point hal.rtos.sleep",
            .wrong_direct_boot_copy => ".ram.ble_heap.rodata has direct-boot load address",
            .truncated_direct_boot_copy => ".ram_text is outside the direct-boot startup copy destination",
            .extra_ram_outside_copy => ".extra_ram is outside the direct-boot startup copy destination",
            .extra_ram_wrong_load => ".extra_ram has direct-boot load address",
        };
    }
};
