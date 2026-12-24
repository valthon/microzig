/* This region is excluded from the allocator, stack and startup zeroing. */
SECTIONS {
    .boot_retained (NOLOAD) : {
        boot_reset_record = .;
        . = ORIGIN(RESET_RAM) + LENGTH(RESET_RAM);
    } > RESET_RAM
}
