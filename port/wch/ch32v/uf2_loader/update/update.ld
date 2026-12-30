ENTRY(update_start)

/* Linked behind the loader like any image, and only in the zero-wait area: the flash
   controller's erase code must run there (CH32FV2x_V3xRM §32.2.1 note), which is the first
   32 KiB on the G6 (CH32V203DS0 Table 2-1 note 1). */
MEMORY
{
    FLASH (rx) : ORIGIN = 0x00002000, LENGTH = 24K
    RAM (rw) : ORIGIN = 0x20000000, LENGTH = 10K
}

SECTIONS
{
    /* Unused bytes read as erased flash, as in loader.ld. */
    .text : {
        FILL(0x39e339e3)
        /* The first page: the jump alone. */
        KEEP(*(.update_start))
        . = ORIGIN(FLASH) + 0x100;
        KEEP(*(.update_resume))
        *(.text .text.*)
        *(.rodata.update_payload)
        *(.rodata .rodata.* .srodata .srodata.*)
        . = ALIGN(1024);
        KEEP(*(.update_trap))
        . = ALIGN(4);
    } > FLASH

    .data : { *(.data .data.* .sdata .sdata.*) } > RAM AT> FLASH

    .bss (NOLOAD) : { *(.bss .bss.* .sbss .sbss.* COMMON) } > RAM

    _stack_top = ORIGIN(RAM) + LENGTH(RAM);

    /DISCARD/ : { *(.eh_frame .eh_frame_hdr .comment .riscv.attributes) }
}

ASSERT(update_start == 0x2000, "update_start must be the image's first word")
ASSERT(update_resume == 0x2100, "the stub jumps to update_resume at 0x00002100")
ASSERT(update_trap % 1024 == 0, "mtvec takes a 1 KiB aligned trap")
ASSERT(ADDR(.text) + SIZEOF(.text) <= 0x8000, "the updater must lie in the zero-wait area")
ASSERT(update_payload_end - update_payload == 8K, "the payload must be the loader's 8 KiB")
ASSERT(SIZEOF(.data) == 0, "the updater copies no initialized data")
