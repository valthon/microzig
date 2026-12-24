ENTRY(_start)
SECTIONS
{

    .user 0x10000000 : {
        KEEP(*(.text.user_entry))
        *(.text .text.* .rodata .rodata.* .srodata .srodata.*)
        . = ALIGN(4096);
    }
    ASSERT(_start == 0x10000000, "unexpected user entry address")
    ASSERT(SIZEOF(.user) == 4096, "user program must fit in one page")
    .writable (NOLOAD) : { *(.data* .sdata* .bss* .sbss*) }
    ASSERT(SIZEOF(.writable) == 0, "user program has unexpected writable sections")
}
