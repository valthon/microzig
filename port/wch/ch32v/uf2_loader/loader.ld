ENTRY(_start)

MEMORY
{
    FLASH (rx) : ORIGIN = 0x00000000, LENGTH = 8K
    RAM (rw) : ORIGIN = 0x20000000, LENGTH = 10K
}

SECTIONS
{
    .text : {
        KEEP(*(.vector))
        *(.text .text.*)
        *(.rodata .rodata.* .srodata .srodata.*)
        . = ALIGN(1024);
        KEEP(*(.trap))
        . = ALIGN(4);
    } > FLASH

    .data : { *(.data .data.* .sdata .sdata.*) } > RAM AT> FLASH

    .bss (NOLOAD) : { *(.bss .bss.* .sbss .sbss.* COMMON) } > RAM

    _stack_top = ORIGIN(RAM) + LENGTH(RAM);

    /DISCARD/ : { *(.eh_frame .eh_frame_hdr .comment .riscv.attributes) }

    /* USBD registers and packet memory */
    R16_USBD_EPR = 0x40005C00;
    R16_USBD_CNTR = 0x40005C40;
    R16_USBD_ISTR = 0x40005C44;
    R16_USBD_DADDR = 0x40005C4C;
    USB_DESCS = 0x40006000;
    USB_EP0_OUT = 0x40006020;
    USB_EP0_IN = 0x40006030;
    USB_EP1_OUT = 0x40006040;
    USB_EP1_IN = 0x400060c0;
}

/* The loader copies no initialized data, and zeroes its state itself. */
ASSERT(SIZEOF(.data) == 0, "the loader must not have initialized data")
